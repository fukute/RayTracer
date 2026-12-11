// =====================================================================
// RenderController.cpp — シーンの読み込み・描画 (別スレッド)・保存・アニメーション書き出し
// =====================================================================
#include "RenderController.h"
#include "GpuTracer.h"
#include "rt_video.h"
#include <QFileInfo>
#include <QFile>
#include <cmath>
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
    exportQuality_ = st.value(QStringLiteral("export/quality"), 2).toInt();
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

void RenderController::generateSpaceBattle(const QUrl& folder) {
    QString base = folder.isEmpty() ? QString() : localPath(folder);
    if (base.isEmpty()) {
        base = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation) + QStringLiteral("/RayTracer");
    }
    const QString dir = base + QStringLiteral("/space_battle_%1").arg(QDateTime::currentDateTime().toString(QStringLiteral("yyyyMMdd_HHmmss")));
    QDir().mkpath(dir + QStringLiteral("/ships"));
    const QStringList files = {QStringLiteral("space_battle.json"), QStringLiteral("ships/a_cruiser.glb"), QStringLiteral("ships/a_fighter.glb"),
                               QStringLiteral("ships/d_carrier.glb"), QStringLiteral("ships/d_fighter.glb"), QStringLiteral("ships/d_fortress.glb")};
    for (const QString& f : files) {
        const QString dst = dir + QLatin1Char('/') + f;
        QFile::remove(dst);
        if (!QFile::copy(QStringLiteral(":/space_battle/") + f, dst)) {
            appendLog(QStringLiteral("❌ ") + tr("保存エラー: %1").arg(dst));
            return;
        }
        QFile::setPermissions(dst, QFile::ReadOwner | QFile::WriteOwner | QFile::ReadGroup | QFile::ReadOther);
    }
    appendLog(QStringLiteral("🚀 ") + tr("宇宙戦闘シーンを作りました: %1").arg(dir));
    loadFromPath(dir + QStringLiteral("/space_battle.json"), QStringLiteral("space_battle.json"));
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
    // カメラワークなどで付けた動きは、同じファイルを読み直しても付け直す
    if (!motionOverlay_.isEmpty() && motionOverlayPath_ == path) {
        std::string sum, err;
        if (auto s2 = rt::motion::applyMotion(*scene, motionOverlay_.toStdString(), &sum, &err)) {
            scene = s2;
            appendLog(QStringLiteral("🎥 ") + tr("付けた動きを付け直しました"));
        }
    } else {
        motionOverlay_.clear();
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
    if (playing_) { playing_ = false; emit playingChanged(); setStatus(tr("停止しました")); }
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
    if (playing_) { playing_ = false; emit playingChanged(); }
}

// ---------------------------------------------------------------- 動き (カメラワーク・動きのファイル・再生)
bool RenderController::hasFloor() const { return scene_ && rt::motion::hasFloor(*scene_); }

QString RenderController::localPath(const QUrl& url) const {
    return url.isLocalFile() ? url.toLocalFile() : url.toString();
}

void RenderController::replaceScene(std::shared_ptr<rt::Scene> scene, const QString& summary) {
    play(false);
    scene_ = scene;
    motionOverlay_ = QString::fromStdString(rt::motion::exportMotion(*scene, sceneName_.toStdString()));
    motionOverlayPath_ = scenePath_;
    if (time_ > duration()) { time_ = 0; emit timeChanged(); }
    emit sceneChanged();
    appendLog(QStringLiteral("🎥 ") + summary);
    emit message(summary);
    render(0);
}

void RenderController::applyCameraWork(int kind, double dur) {
    if (!scene_) return;
    std::string sum, err;
    auto s = rt::motion::applyCameraWork(*scene_, (rt::CameraWork)qBound(0, kind, 8), dur, fps() > 0 ? fps() : 24,
                                         (uint64_t)QDateTime::currentMSecsSinceEpoch(), &sum, &err);
    if (!s) { appendLog(QStringLiteral("❌ ") + QString::fromStdString(err)); return; }
    replaceScene(s, tr("カメラワーク: %1").arg(QString::fromStdString(sum)));
}

void RenderController::saveMotion(const QUrl& url) {
    if (!scene_) return;
    const std::string text = rt::motion::exportMotion(*scene_, QFileInfo(sceneName_).completeBaseName().toStdString());
    if (text.empty()) { emit message(tr("このシーンには動きがありません")); return; }
    QString path = localPath(url);
    if (!path.endsWith(QStringLiteral(".json"), Qt::CaseInsensitive)) path += QStringLiteral(".anim.json");
    QFile f(path);
    if (!f.open(QIODevice::WriteOnly) || f.write(text.data(), (qint64)text.size()) < 0) {
        appendLog(QStringLiteral("❌ ") + tr("保存エラー: %1").arg(path)); return;
    }
    appendLog(QStringLiteral("💾 ") + tr("動きを保存しました: %1").arg(path));
    emit message(tr("動きを保存しました: %1").arg(path));
}

void RenderController::loadMotion(const QUrl& url) {
    if (!scene_) return;
    QFile f(localPath(url));
    if (!f.open(QIODevice::ReadOnly)) { appendLog(QStringLiteral("❌ ") + tr("読み込みエラー: %1").arg(f.fileName())); return; }
    const QByteArray data = f.readAll();
    std::string sum, err;
    auto s = rt::motion::applyMotion(*scene_, std::string(data.constData(), (size_t)data.size()), &sum, &err);
    if (!s) { appendLog(QStringLiteral("❌ ") + QString::fromStdString(err)); emit message(QString::fromStdString(err)); return; }
    replaceScene(s, tr("動きを読み込みました: %1").arg(QString::fromStdString(sum)));
}

void RenderController::saveScene(const QUrl& url) {
    if (!scene_) return;
    QString path = localPath(url);
    if (!path.endsWith(QStringLiteral(".json"), Qt::CaseInsensitive)) path += QStringLiteral(".json");
    const std::string text = rt::motion::sceneText(*scene_);
    QFile f(path);
    if (!f.open(QIODevice::WriteOnly) || f.write(text.data(), (qint64)text.size()) < 0) {
        appendLog(QStringLiteral("❌ ") + tr("保存エラー: %1").arg(path)); return;
    }
    appendLog(QStringLiteral("💾 ") + tr("シーンを保存しました: %1").arg(path));
    emit message(tr("シーンを保存しました: %1").arg(path));
}

void RenderController::play(bool on) {
    if (on == playing_) return;
    if (!on) { playing_ = false; cancel_ = true; emit playingChanged(); return; }
    if (!scene_ || duration() <= 0) return;
    auto scene = scene_;
    const double dur = duration(), start = time_ >= dur ? 0 : time_;
    rt::RenderRequest base = baseRequest();
    base.quality = rt::Quality::Preview;
    base.samplesPerPixel = 2;
    base.adaptive = false;
    startJob([this, scene, dur, start, base]() {
        // 1 フレーム描くごとに、かかった実時間だけ時刻を進める (遅いときはフレームを飛ばす)
        QElapsedTimer clock; clock.start();
        while (!cancel_) {
            const double t = std::fmod(start + clock.elapsed() / 1000.0, dur);
            rt::RenderRequest req = base;
            req.time = t;
            rt::Image img = renderFrame(*scene, req, nullptr, nullptr);
            if (cancel_) break;
            publish(img);
            QMetaObject::invokeMethod(this, [this, t]() { time_ = t; emit timeChanged(); }, Qt::QueuedConnection);
        }
    });
    playing_ = true;
    emit playingChanged();
    setStatus(tr("再生中 (プレビューの画質)"));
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

void RenderController::setExportQuality(int q) {
    q = qBound(0, q, 2);
    if (q == exportQuality_) return;
    exportQuality_ = q;
    QSettings().setValue(QStringLiteral("export/quality"), q);
    emit optionsChanged();
}

QString RenderController::videoInfo() const {
    std::string info;
    rt::VideoWriter::available(&info);
    return QString::fromStdString(info);
}

void RenderController::exportFrames(const QString& what, std::function<bool(int, const rt::Image&)> frame, std::function<bool()> done) {
    auto scene = scene_;
    const int frames = qMax(1, int(duration() * fps() + 0.5));
    const double f = fps();
    appendLog(QStringLiteral("🎬 ") + tr("アニメーション書き出し開始: %1 フレーム → %2").arg(frames).arg(what));
    setStatus(tr("アニメーションを書き出し中…"));
    rt::RenderRequest base = baseRequest();
    base.quality = exportQuality_ == 0 ? rt::Quality::Preview : (exportQuality_ == 1 ? rt::Quality::Medium : rt::Quality::Full);
    startJob([this, scene, frames, f, what, base, frame, done]() {
        bool ok = true;
        QElapsedTimer timer; timer.start();
        for (int i = 0; i < frames && !cancel_ && ok; ++i) {
            rt::RenderRequest req = base;
            req.time = i / f;
            rt::Image img = renderFrame(*scene, req, [this, i, frames](double p, const rt::Image*) {
                double total = (i + p) / frames;
                QMetaObject::invokeMethod(this, [this, total]() { progress_ = total; emit progressChanged(); }, Qt::QueuedConnection);
            }, nullptr);
            if (cancel_) break;
            publish(img);
            ok = frame(i, img);
            const double sec = timer.elapsed() / 1000.0;
            QMetaObject::invokeMethod(this, [this, i, frames, ok, sec]() {
                if (!ok) appendLog(QStringLiteral("❌ ") + tr("書き出しエラー (フレーム %1)").arg(i + 1));
                // 残り時間の目安
                const double left = sec / (i + 1) * (frames - i - 1);
                setStatus(tr("フレーム %1 / %2 (残り約 %3 秒)").arg(i + 1).arg(frames).arg(left, 0, 'f', 0));
            }, Qt::QueuedConnection);
        }
        bool cancelled = cancel_.load();
        bool finished = done() && ok && !cancelled;
        QMetaObject::invokeMethod(this, [this, cancelled, finished, what]() {
            if (cancelled) { setStatus(tr("停止しました")); appendLog(QStringLiteral("⏹ ") + tr("停止しました")); return; }
            progress_ = 1; emit progressChanged();
            setStatus(finished ? tr("完了") : tr("書き出しに失敗しました"));
            const QString msg = finished ? tr("書き出し完了: %1").arg(what) : tr("書き出しに失敗しました: %1").arg(what);
            appendLog((finished ? QStringLiteral("✅ ") : QStringLiteral("❌ ")) + msg);
            emit message(msg);
        }, Qt::QueuedConnection);
    });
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
    exportFrames(dir, [scene, dir](int i, const rt::Image& img) {
        std::vector<unsigned char> px = rt::toRGBA8(img, scene->settings());
        QImage q(px.data(), img.width, img.height, img.width * 4, QImage::Format_RGBA8888);
        return q.save(dir + QStringLiteral("/frame_%1.png").arg(i, 4, 10, QLatin1Char('0')), "PNG");
    }, [] { return true; });
}

void RenderController::exportVideo(const QUrl& url) {
    if (!scene_ || duration() <= 0) return;
    QString path = url.isEmpty() ? QString() : (url.isLocalFile() ? url.toLocalFile() : url.toString());
    if (path.isEmpty()) {
        QString base = QStandardPaths::writableLocation(QStandardPaths::MoviesLocation);
        if (base.isEmpty()) base = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
        QDir().mkpath(base + QStringLiteral("/RayTracer"));
        path = base + QStringLiteral("/RayTracer/%1_%2.mp4").arg(QFileInfo(sceneName_).completeBaseName(),
                                                                 QDateTime::currentDateTime().toString(QStringLiteral("yyyyMMdd_HHmmss")));
    }
    if (!path.endsWith(QStringLiteral(".mp4"), Qt::CaseInsensitive)) path += QStringLiteral(".mp4");
    std::string info;
    if (!rt::VideoWriter::available(&info)) {
        const QString msg = tr("MP4 を書き出せません: %1").arg(QString::fromStdString(info));
        appendLog(QStringLiteral("❌ ") + msg);
        emit message(msg);
        return;
    }
    auto scene = scene_;
    auto writer = std::make_shared<std::unique_ptr<rt::VideoWriter>>();
    const double f = fps();
    exportFrames(path, [this, scene, writer, path, f](int, const rt::Image& img) {
        if (!*writer) {
            std::string err, used;
            *writer = rt::VideoWriter::open(path.toStdString(), img.width, img.height, f, 0, &err, &used);
            const QString note = *writer ? QStringLiteral("🎞 MP4 (H.264, %1) %2×%3").arg(QString::fromStdString(used)).arg(img.width & ~1).arg(img.height & ~1)
                                         : QStringLiteral("❌ MP4: ") + QString::fromStdString(err);
            QMetaObject::invokeMethod(this, [this, note]() { appendLog(note); }, Qt::QueuedConnection);
            if (!*writer) return false;
        }
        return (*writer)->addFrame(rt::toRGBA8(img, scene->settings()).data());
    }, [writer]() { return *writer && (*writer)->finish(); });
}
