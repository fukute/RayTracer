// =====================================================================
// RenderController.cpp — シーンの読み込み・描画 (別スレッド)・保存・アニメーション書き出し
// =====================================================================
#include "RenderController.h"
#include "GpuTracer.h"
#include <QCoreApplication>
#include <QDateTime>
#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QFileInfo>
#include <QSettings>
#include <QStandardPaths>
#include <QTimer>

RenderController::RenderController(QObject* parent) : QObject(parent) {
    status_ = tr("シーンが読み込まれていません");
    QSettings st;
    denoise_ = st.value(QStringLiteral("render/denoise"), true).toBool();
    adaptive_ = st.value(QStringLiteral("render/adaptive"), true).toBool();
    renderer_ = st.value(QStringLiteral("render/renderer"), 0).toInt();
    GpuTracer::instance();      // OpenGL の下書き面は画面のスレッドで作る
    if (renderer_ == 1 && !checkGpu()) renderer_ = 0;
}

void RenderController::setRenderer(int r) {
    r = qBound(0, r, 1);
    if (r == 1 && !checkGpu()) {
        appendLog(QStringLiteral("⚠️ ") + tr("GPU は使えません: %1").arg(gpuInfo_));
        emit message(tr("GPU は使えません: %1").arg(gpuInfo_));
        r = 0;
    }
    if (renderer_ == r) { emit optionsChanged(); return; }
    renderer_ = r;
    QSettings().setValue(QStringLiteral("render/renderer"), r);
    if (r == 1) appendLog(QStringLiteral("🖥 GPU: ") + gpuInfo_);
    emit optionsChanged();
}

bool RenderController::checkGpu() {
    QString info;
    bool ok = GpuTracer::instance().available(&info);
    gpuInfo_ = info;
    emit optionsChanged();
    return ok;
}

rt::Image RenderController::renderFrame(const rt::Scene& scene, const rt::RenderRequest& req,
                                        const std::function<void(double, const rt::Image*)>& progress, QString* note) {
    if (renderer_ == 1) {
        rt::GpuScene gs;
        std::string err;
        if (rt::bakeGpuScene(scene, req, gs, &err)) {
            if (note) *note = tr("GPU: 三角形 %1").arg((qulonglong)gs.triangleCount);
            std::vector<float> sums; int done = 0; QString gerr;
            rt::RenderRequest quick = req; quick.denoise = false;
            const int spp = gs.samplesPerPixel;
            bool ok = GpuTracer::instance().render(gs, spp, &cancel_, [&](int n, const std::vector<float>* partial) {
                if (progress) {
                    if (partial) { rt::Image im = rt::resolveGpuImage(gs, quick, *partial, n); progress((double)n / spp, &im); }
                    else progress((double)n / spp, nullptr);
                }
            }, sums, done, &gerr);
            if (ok) return rt::resolveGpuImage(gs, req, sums, done);
            const QString msg = tr("GPU で描けなかったので CPU で描きます: %1").arg(gerr);
            QMetaObject::invokeMethod(this, [this, msg]() { appendLog(QStringLiteral("⚠️ ") + msg); }, Qt::QueuedConnection);
        }
    }
    rt::Renderer r;
    return r.render(scene, req, progress, &cancel_);
}

RenderController::~RenderController() {
    cancel_ = true;
    if (worker_.joinable()) worker_.join();
}

QStringList RenderController::samples() const {
    return {QStringLiteral("full_scene"), QStringLiteral("showcase_scene"), QStringLiteral("advanced_scene")};
}

bool RenderController::isMobile() const {
#if defined(Q_OS_ANDROID) || defined(Q_OS_IOS)
    return true;
#else
    return false;
#endif
}

bool RenderController::hasImage() const {
    QMutexLocker l(&imageMutex_);
    return !image_.isNull();
}

QImage RenderController::image() const {
    QMutexLocker l(&imageMutex_);
    return image_;
}

QString RenderController::sceneInfo() const {
    if (!scene_) return QString();
    const auto& s = scene_->settings();
    QString t = tr("オブジェクト: %1 / 光源: %2 / 材質: %3").arg(scene_->objectCount()).arg(scene_->lightCount()).arg(scene_->materialCount());
    t += QLatin1Char('\n') + tr("解像度: %1×%2, サンプル数: %3").arg(s.width).arg(s.height).arg(s.samplesPerPixel);
    if (duration() > 0) t += QLatin1Char('\n') + tr("アニメーション: %1 秒 @ %2 fps").arg(duration(), 0, 'f', 1).arg(fps(), 0, 'f', 0);
    return t;
}

void RenderController::setTime(double t) {
    t = qBound(0.0, t, qMax(0.0, duration()));
    if (qFuzzyCompare(t + 1, time_ + 1)) return;
    time_ = t;
    emit timeChanged();
}

// ---------------------------------------------------------------- 描画の設定 (ノイズ除去・適応サンプリング)
void RenderController::setDenoise(bool on) {
    if (denoise_ == on) return;
    denoise_ = on;
    QSettings().setValue(QStringLiteral("render/denoise"), on);
    emit optionsChanged();
}

void RenderController::setAdaptive(bool on) {
    if (adaptive_ == on) return;
    adaptive_ = on;
    QSettings().setValue(QStringLiteral("render/adaptive"), on);
    emit optionsChanged();
}

rt::RenderRequest RenderController::baseRequest() const {
    rt::RenderRequest r;
    r.denoise = denoise_;
    r.adaptive = adaptive_;
    return r;
}

void RenderController::setStatus(const QString& s) {
    status_ = s;
    emit statusChanged();
}

void RenderController::appendLog(const QString& line) {
    log_.append(line);
    while (log_.size() > 300) log_.removeFirst();
    emit logChanged();
}

void RenderController::clearLog() {
    log_.clear();
    emit logChanged();
}

// ---------------------------------------------------------------- 読み込み
void RenderController::openScene(const QUrl& url) {
    QString path = url.isLocalFile() ? url.toLocalFile() : url.toString();
    if (path.startsWith(QLatin1String("qrc:"))) path = path.mid(3);
    QString name = url.fileName();
    if (name.isEmpty()) name = QFileInfo(path).fileName();
    loadFromPath(path, name);
}

void RenderController::openSample(const QString& name) {
    loadFromPath(QStringLiteral(":/samples/%1.json").arg(name), name + QStringLiteral(".json"));
}

void RenderController::reload() {
    if (!scenePath_.isEmpty()) loadFromPath(scenePath_, sceneName_);
}

void RenderController::loadFromPath(const QString& path, const QString& displayName) {
    // 大きな glTF は読み込みに数秒かかるので、別スレッドで読む (画面を固めない)
    setStatus(tr("読み込み中… %1").arg(displayName));
    appendLog(QStringLiteral("📂 ") + tr("読み込み中… %1").arg(displayName));
    startJob([this, path, displayName]() {
        std::string err;
        std::shared_ptr<rt::Scene> scene = rt::Scene::loadFile(path.toStdString(), &err);
        const QString e = QString::fromStdString(err);
        QMetaObject::invokeMethod(this, [this, scene, e, path, displayName]() { finishLoad(scene, e, path, displayName); },
                                  Qt::QueuedConnection);
    });
}

void RenderController::finishLoad(std::shared_ptr<rt::Scene> scene, const QString& err, const QString& path, const QString& displayName) {
    if (!scene) {
        appendLog(QStringLiteral("❌ ") + tr("読み込みエラー: %1").arg(err));
        setStatus(tr("読み込みエラー: %1").arg(err));
        return;
    }
    scene_ = scene;
    scenePath_ = path;
    sceneName_ = displayName;
    time_ = 0;
    emit timeChanged();
    emit sceneChanged();
    appendLog(QStringLiteral("✅ ") + tr("シーン読み込み完了: %1").arg(displayName));
    setStatus(tr("待機中"));
    render(0);    // まずプレビューを描く
}

// ---------------------------------------------------------------- 描画
void RenderController::startJob(std::function<void()> job) {
    cancel_ = true;
    if (worker_.joinable()) worker_.join();
    cancel_ = false;
    rendering_ = true;
    progress_ = 0;
    emit renderingChanged();
    emit progressChanged();
    const int id = ++jobId_;
    worker_ = std::thread([this, job, id]() {
        job();
        QMetaObject::invokeMethod(this, [this, id]() { finishJob(id); }, Qt::QueuedConnection);
    });
}

void RenderController::finishJob(int id) {
    if (id != jobId_) return;     // 後から始めた仕事がまだ動いている
    rendering_ = false;
    emit renderingChanged();
}

void RenderController::publish(const rt::Image& img) {
    if (!scene_) return;
    std::vector<unsigned char> px = rt::toRGBA8(img, scene_->settings());
    QImage q(px.data(), img.width, img.height, img.width * 4, QImage::Format_RGBA8888);
    QImage copy = q.copy();
    {
        QMutexLocker l(&imageMutex_);
        image_ = copy;
    }
    QMetaObject::invokeMethod(this, [this]() { ++frameId_; emit frameChanged(); }, Qt::QueuedConnection);
}

void RenderController::render(int quality) {
    if (!scene_) return;
    auto scene = scene_;
    rt::RenderRequest req = baseRequest();
    req.time = time_;
    req.quality = quality == 0 ? rt::Quality::Preview : (quality == 1 ? rt::Quality::Medium : rt::Quality::Full);
    const QString names[3] = {tr("プレビュー"), tr("ミディアム"), tr("フル品質")};
    const QString qname = names[qBound(0, quality, 2)];
    setStatus(tr("%1 を描画中…").arg(qname));
    appendLog(QStringLiteral("🎨 ") + tr("パストレーシング開始 (t=%1s, %2)").arg(time_, 0, 'f', 2).arg(qname));
    startJob([this, scene, req, qname]() {
        QElapsedTimer timer; timer.start();
        QElapsedTimer throttle; throttle.start();
        QString note;
        rt::Image img = renderFrame(*scene, req, [this, &throttle](double p, const rt::Image* partial) {
            QMetaObject::invokeMethod(this, [this, p]() { progress_ = p; emit progressChanged(); }, Qt::QueuedConnection);
            if (partial && throttle.elapsed() > 150) { publish(*partial); throttle.restart(); }
        }, &note);
        if (!note.isEmpty())
            QMetaObject::invokeMethod(this, [this, note]() { appendLog(QStringLiteral("🖥 ") + note); }, Qt::QueuedConnection);
        bool cancelled = cancel_.load();
        if (!img.rgb.empty()) publish(img);
        double sec = timer.elapsed() / 1000.0;
        QMetaObject::invokeMethod(this, [this, sec, cancelled, qname]() {
            if (cancelled) {
                setStatus(tr("停止しました"));
                appendLog(QStringLiteral("⏹ ") + tr("停止しました"));
            } else {
                progress_ = 1; emit progressChanged();
                setStatus(tr("完了 (%1 秒)").arg(sec, 0, 'f', 2));
                appendLog(QStringLiteral("✅ ") + tr("%1 完了 (%2 秒)").arg(qname).arg(sec, 0, 'f', 2));
            }
        }, Qt::QueuedConnection);
    });
}

void RenderController::cancel() {
    cancel_ = true;
}

// ---------------------------------------------------------------- 保存
QString RenderController::defaultImagePath() const {
    QString dir = QStandardPaths::writableLocation(QStandardPaths::PicturesLocation);
    if (dir.isEmpty()) dir = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
    QDir().mkpath(dir + QStringLiteral("/RayTracer"));
    return dir + QStringLiteral("/RayTracer/render_%1.png").arg(QDateTime::currentDateTime().toString(QStringLiteral("yyyyMMdd_HHmmss")));
}

bool RenderController::saveImage(const QUrl& url) {
    QImage img = image();
    if (img.isNull()) return false;
    QString path = url.isEmpty() ? defaultImagePath() : (url.isLocalFile() ? url.toLocalFile() : url.toString());
    QFile f(path);
    bool ok = f.open(QIODevice::WriteOnly) && img.save(&f, "PNG");
    appendLog(ok ? QStringLiteral("💾 ") + tr("保存しました: %1").arg(path) : QStringLiteral("❌ ") + tr("保存エラー: %1").arg(path));
    emit message(ok ? tr("保存しました: %1").arg(path) : tr("保存エラー: %1").arg(path));
    return ok;
}

void RenderController::exportAnimation(const QUrl& folder) {
    if (!scene_ || duration() <= 0) return;
    QString dir = folder.isEmpty() ? QString() : (folder.isLocalFile() ? folder.toLocalFile() : folder.toString());
    if (dir.isEmpty()) {
        QString base = QStandardPaths::writableLocation(QStandardPaths::PicturesLocation);
        if (base.isEmpty()) base = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
        dir = base + QStringLiteral("/RayTracer/frames_%1").arg(QDateTime::currentDateTime().toString(QStringLiteral("yyyyMMdd_HHmmss")));
    }
    QDir().mkpath(dir);
    auto scene = scene_;
    const int frames = qMax(1, int(duration() * fps() + 0.5));
    const double f = fps();
    appendLog(QStringLiteral("🎬 ") + tr("アニメーション書き出し開始: %1 フレーム → %2").arg(frames).arg(dir));
    setStatus(tr("アニメーションを書き出し中…"));
    const rt::RenderRequest base = baseRequest();
    startJob([this, scene, frames, f, dir, base]() {
        for (int i = 0; i < frames && !cancel_; ++i) {
            rt::RenderRequest req = base;
            req.time = i / f;
            rt::Image img = renderFrame(*scene, req, [this, i, frames](double p, const rt::Image*) {
                double total = (i + p) / frames;
                QMetaObject::invokeMethod(this, [this, total]() { progress_ = total; emit progressChanged(); }, Qt::QueuedConnection);
            }, nullptr);
            if (cancel_) break;
            publish(img);
            std::vector<unsigned char> px = rt::toRGBA8(img, scene->settings());
            QImage q(px.data(), img.width, img.height, img.width * 4, QImage::Format_RGBA8888);
            QString path = dir + QStringLiteral("/frame_%1.png").arg(i, 4, 10, QLatin1Char('0'));
            bool ok = q.save(path, "PNG");
            QMetaObject::invokeMethod(this, [this, i, frames, ok, path]() {
                appendLog(ok ? tr("フレーム %1 / %2 完了").arg(i + 1).arg(frames) : QStringLiteral("❌ ") + tr("保存エラー: %1").arg(path));
                setStatus(tr("フレーム %1 / %2").arg(i + 1).arg(frames));
            }, Qt::QueuedConnection);
        }
        bool cancelled = cancel_.load();
        QMetaObject::invokeMethod(this, [this, cancelled, dir]() {
            setStatus(cancelled ? tr("停止しました") : tr("完了"));
            if (!cancelled) {
                appendLog(QStringLiteral("✅ ") + tr("PNG シーケンス書き出し完了: %1").arg(dir));
                emit message(tr("PNG シーケンス書き出し完了: %1").arg(dir));
            }
        }, Qt::QueuedConnection);
    });
}
