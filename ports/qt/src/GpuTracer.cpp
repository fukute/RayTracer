// =====================================================================
// GpuTracer.cpp — GPU パストレーサ (OpenGL コンピュートシェーダ) の実行係
// Runs ports/qt/gpu/pathtrace.comp with OpenGL on a dedicated thread.
// =====================================================================
#include "GpuTracer.h"
#include <QElapsedTimer>
#include <QFile>
#include <QOffscreenSurface>
#include <QOpenGLContext>
#include <QOpenGLExtraFunctions>
#include <QSurfaceFormat>
#include <cstring>

#ifndef GL_SHADER_STORAGE_BUFFER
#define GL_SHADER_STORAGE_BUFFER 0x90D2
#endif
#ifndef GL_COMPUTE_SHADER
#define GL_COMPUTE_SHADER 0x91B9
#endif
#ifndef GL_SHADER_STORAGE_BARRIER_BIT
#define GL_SHADER_STORAGE_BARRIER_BIT 0x00002000
#endif
#ifndef GL_BUFFER_UPDATE_BARRIER_BIT
#define GL_BUFFER_UPDATE_BARRIER_BIT 0x00000200
#endif
#ifndef GL_MAP_READ_BIT
#define GL_MAP_READ_BIT 0x0001
#endif
#ifndef GL_MAX_SHADER_STORAGE_BLOCK_SIZE
#define GL_MAX_SHADER_STORAGE_BLOCK_SIZE 0x90DE
#endif

// ---------------------------------------------------------------- GPU のスレッドで動く係
class GpuWorker : public QObject {
public:
    QOffscreenSurface* surface = nullptr;
    QOpenGLContext* ctx = nullptr;
    QOpenGLExtraFunctions* gl = nullptr;
    GLuint program = 0;
    bool tried = false, ok = false;
    QString info;

    bool init() {
        if (tried) return ok;
        tried = true;
        ctx = new QOpenGLContext();
        QSurfaceFormat fmt = surface->format();
        ctx->setFormat(fmt);
        if (!ctx->create()) { info = QStringLiteral("OpenGL context could not be created"); return false; }
        if (!ctx->makeCurrent(surface)) { info = QStringLiteral("OpenGL makeCurrent failed"); return false; }
        const bool es = ctx->isOpenGLES();
        const QSurfaceFormat f = ctx->format();
        const bool hasCompute = es ? (f.version() >= qMakePair(3, 1)) : (f.version() >= qMakePair(4, 3));
        gl = ctx->extraFunctions();
        const char* renderer = (const char*)gl->glGetString(GL_RENDERER);
        const QString name = QString::fromLatin1(renderer ? renderer : "?");
        if (!hasCompute) {
            info = QStringLiteral("%1: OpenGL %2.%3 (compute shaders need OpenGL 4.3 / ES 3.1)")
                       .arg(name).arg(f.majorVersion()).arg(f.minorVersion());
            return false;
        }
        QFile src(QStringLiteral(":/gpu/pathtrace.comp"));
        if (!src.open(QIODevice::ReadOnly)) { info = QStringLiteral("shader not found"); return false; }
        QByteArray code = es ? QByteArrayLiteral("#version 310 es\nprecision highp float;\nprecision highp int;\n")
                             : QByteArrayLiteral("#version 430 core\n");
        code += src.readAll();
        GLuint sh = gl->glCreateShader(GL_COMPUTE_SHADER);
        const char* p = code.constData();
        gl->glShaderSource(sh, 1, &p, nullptr);
        gl->glCompileShader(sh);
        GLint status = 0;
        gl->glGetShaderiv(sh, GL_COMPILE_STATUS, &status);
        if (!status) {
            char log[4096] = {0};
            gl->glGetShaderInfoLog(sh, sizeof log - 1, nullptr, log);
            info = name + QStringLiteral(": shader compile error: ") + QString::fromLatin1(log).left(1200);
            return false;
        }
        program = gl->glCreateProgram();
        gl->glAttachShader(program, sh);
        gl->glLinkProgram(program);
        gl->glDeleteShader(sh);
        gl->glGetProgramiv(program, GL_LINK_STATUS, &status);
        if (!status) {
            char log[4096] = {0};
            gl->glGetProgramInfoLog(program, sizeof log - 1, nullptr, log);
            info = name + QStringLiteral(": shader link error: ") + QString::fromLatin1(log).left(1200);
            return false;
        }
        info = QStringLiteral("%1 (OpenGL%2 %3.%4)").arg(name, es ? QStringLiteral(" ES") : QString())
                   .arg(f.majorVersion()).arg(f.minorVersion());
        ok = true;
        return true;
    }

    GLuint buffer(const void* data, size_t bytes) {
        GLuint b = 0;
        gl->glGenBuffers(1, &b);
        gl->glBindBuffer(GL_SHADER_STORAGE_BUFFER, b);
        gl->glBufferData(GL_SHADER_STORAGE_BUFFER, (GLsizeiptr)std::max<size_t>(bytes, 16), nullptr, GL_STATIC_DRAW);
        if (data && bytes) gl->glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, (GLsizeiptr)bytes, data);
        return b;
    }

    bool readSums(GLuint acc, size_t n, std::vector<float>& out) {
        gl->glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT | GL_BUFFER_UPDATE_BARRIER_BIT);
        gl->glBindBuffer(GL_SHADER_STORAGE_BUFFER, acc);
        void* p = gl->glMapBufferRange(GL_SHADER_STORAGE_BUFFER, 0, (GLsizeiptr)(n * 4 * sizeof(float)), GL_MAP_READ_BIT);
        if (!p) return false;
        out.resize(n * 4);
        std::memcpy(out.data(), p, n * 4 * sizeof(float));
        gl->glUnmapBuffer(GL_SHADER_STORAGE_BUFFER);
        return true;
    }

    bool render(const rt::GpuScene& s, int samples, const std::atomic<bool>* cancel,
                const std::function<void(int, const std::vector<float>*)>& progress,
                std::vector<float>& sums, int& done, QString* error) {
        done = 0;
        if (!init()) { if (error) *error = info; return false; }
        ctx->makeCurrent(surface);
        GLint maxBlock = 0;
        gl->glGetIntegerv(GL_MAX_SHADER_STORAGE_BLOCK_SIZE, &maxBlock);
        size_t biggest = std::max({s.triangles.size() * 4, s.texels.size() * 4, s.bvh.size() * 4});
        if (maxBlock > 0 && biggest > (size_t)(unsigned)maxBlock) {
            if (error) *error = QStringLiteral("scene is too large for this GPU (%1 MB > %2 MB)").arg(biggest >> 20).arg(maxBlock >> 20);
            return false;
        }
        const size_t N = (size_t)s.width * s.height;
        GLuint bufs[8] = {
            buffer(s.triangles.data(), s.triangles.size() * 4), buffer(s.bvh.data(), s.bvh.size() * 4),
            buffer(s.materials.data(), s.materials.size() * 4), buffer(s.textures.data(), s.textures.size() * 4),
            buffer(s.texels.data(), s.texels.size() * 4), buffer(s.lights.data(), s.lights.size() * 4),
            buffer(s.planes.data(), s.planes.size() * 4), buffer(nullptr, N * 16)};
        std::vector<float> zero(N * 4, 0.f);
        gl->glBindBuffer(GL_SHADER_STORAGE_BUFFER, bufs[7]);
        gl->glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, (GLsizeiptr)(N * 16), zero.data());
        for (GLuint i = 0; i < 8; ++i) gl->glBindBufferBase(GL_SHADER_STORAGE_BUFFER, i, bufs[i]);

        gl->glUseProgram(program);
        auto loc = [&](const char* n) { return gl->glGetUniformLocation(program, n); };
        gl->glUniform2i(loc("uSize"), s.width, s.height);
        gl->glUniform1i(loc("uMaxDepth"), s.maxDepth);
        gl->glUniform1i(loc("uNumLights"), (GLint)s.lightCount);
        gl->glUniform1i(loc("uNumPlanes"), (GLint)s.planeCount);
        gl->glUniform1i(loc("uHasTris"), s.triangleCount > 0 ? 1 : 0);
        gl->glUniform4fv(loc("uCam"), 6, s.camera);
        gl->glUniform4fv(loc("uSky"), 3, s.sky);

        // 1 回のディスパッチは短く (Windows は 2 秒を超えると GPU がリセットされる)。かかった時間で行数を調整
        int rows = std::min(s.height, 16);
        QElapsedTimer preview; preview.start();
        bool failed = false;
        for (int sIdx = 0; sIdx < samples && !failed; ++sIdx) {
            if (cancel && cancel->load()) break;
            for (int y0 = 0; y0 < s.height;) {
                if (cancel && cancel->load()) break;
                int n = std::min(rows, s.height - y0);
                gl->glUniform1i(loc("uRow0"), y0);
                gl->glUniform1i(loc("uFrame"), sIdx);
                QElapsedTimer t; t.start();
                gl->glDispatchCompute((GLuint)((s.width + 7) / 8), (GLuint)((n + 7) / 8), 1);
                gl->glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
                gl->glFinish();
                if (gl->glGetError() == 0x0505 /* GL_OUT_OF_MEMORY */) { failed = true; break; }
                const qint64 ms = t.elapsed();
                y0 += n;
                if (ms < 25) rows = std::min(s.height, rows * 2);
                else if (ms > 80 && rows > 8) rows = std::max(8, rows / 2);
            }
            if (cancel && cancel->load()) break;
            done = sIdx + 1;
            if (progress) {
                if (preview.elapsed() > 400 && done < samples) {
                    std::vector<float> partial;
                    if (readSums(bufs[7], N, partial)) progress(done, &partial);
                    preview.restart();
                } else {
                    progress(done, nullptr);
                }
            }
        }
        bool okRead = done > 0 && readSums(bufs[7], N, sums);
        gl->glDeleteBuffers(8, bufs);
        if (failed) { if (error) *error = QStringLiteral("GPU out of memory"); return false; }
        if (!okRead && done > 0) { if (error) *error = QStringLiteral("cannot read the result from the GPU"); return false; }
        return true;
    }
};

// ---------------------------------------------------------------- 窓口
GpuTracer& GpuTracer::instance() {
    static GpuTracer t;
    return t;
}

GpuTracer::GpuTracer() {
    // 下書き面は画面のスレッドで作る決まり
    QSurfaceFormat fmt = QSurfaceFormat::defaultFormat();
    if (QOpenGLContext::openGLModuleType() == QOpenGLContext::LibGLES) {
        fmt.setRenderableType(QSurfaceFormat::OpenGLES);
        fmt.setVersion(3, 1);
    } else {
        fmt.setRenderableType(QSurfaceFormat::OpenGL);
        fmt.setVersion(4, 3);
        fmt.setProfile(QSurfaceFormat::CoreProfile);
    }
    surface_ = new QOffscreenSurface();
    surface_->setFormat(fmt);
    surface_->create();
    worker_ = new GpuWorker();
    worker_->surface = surface_;
    worker_->moveToThread(&thread_);
    thread_.setObjectName(QStringLiteral("GPU"));
    thread_.start();
}

GpuTracer::~GpuTracer() {
    thread_.quit();
    thread_.wait();
}

bool GpuTracer::available(QString* info) {
    bool ok = false; QString msg;
    QMetaObject::invokeMethod(worker_, [&]() { ok = worker_->init(); msg = worker_->info; },
                              QThread::currentThread() == &thread_ ? Qt::DirectConnection : Qt::BlockingQueuedConnection);
    if (info) *info = msg;
    return ok;
}

bool GpuTracer::render(const rt::GpuScene& scene, int samples, const std::atomic<bool>* cancel,
                       const std::function<void(int, const std::vector<float>*)>& progress,
                       std::vector<float>& sums, int& samplesDone, QString* error) {
    bool ok = false;
    QMetaObject::invokeMethod(worker_, [&]() { ok = worker_->render(scene, samples, cancel, progress, sums, samplesDone, error); },
                              Qt::BlockingQueuedConnection);
    return ok;
}
