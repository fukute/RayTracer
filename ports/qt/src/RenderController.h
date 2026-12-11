// =====================================================================
// RenderController.h — Qt 版の画面と共通コア (rtcore) をつなぐ係
// Bridges the QML user interface and the portable C++ core.
// =====================================================================
#pragma once
#include <QImage>
#include <QMutex>
#include <QObject>
#include <QQuickImageProvider>
#include <QStringList>
#include <QUrl>
#include <atomic>
#include <memory>
#include <thread>
#include "rt_core.h"

class RenderController : public QObject {
    Q_OBJECT
    Q_PROPERTY(bool sceneLoaded READ sceneLoaded NOTIFY sceneChanged)
    Q_PROPERTY(QString sceneName READ sceneName NOTIFY sceneChanged)
    Q_PROPERTY(QString sceneInfo READ sceneInfo NOTIFY sceneChanged)
    Q_PROPERTY(double duration READ duration NOTIFY sceneChanged)
    Q_PROPERTY(double fps READ fps NOTIFY sceneChanged)
    Q_PROPERTY(double time READ time WRITE setTime NOTIFY timeChanged)
    Q_PROPERTY(bool rendering READ rendering NOTIFY renderingChanged)
    Q_PROPERTY(double progress READ progress NOTIFY progressChanged)
    Q_PROPERTY(QString status READ status NOTIFY statusChanged)
    Q_PROPERTY(int frameId READ frameId NOTIFY frameChanged)
    Q_PROPERTY(bool hasImage READ hasImage NOTIFY frameChanged)
    Q_PROPERTY(QStringList logLines READ logLines NOTIFY logChanged)
    Q_PROPERTY(QStringList samples READ samples CONSTANT)
    Q_PROPERTY(bool isMobile READ isMobile CONSTANT)
    Q_PROPERTY(bool denoise READ denoise WRITE setDenoise NOTIFY optionsChanged)
    Q_PROPERTY(bool adaptive READ adaptive WRITE setAdaptive NOTIFY optionsChanged)
    Q_PROPERTY(int renderer READ renderer WRITE setRenderer NOTIFY optionsChanged)
    Q_PROPERTY(QString gpuInfo READ gpuInfo NOTIFY optionsChanged)

public:
    explicit RenderController(QObject* parent = nullptr);
    ~RenderController() override;

    bool sceneLoaded() const { return scene_ != nullptr; }
    QString sceneName() const { return sceneName_; }
    QString sceneInfo() const;
    double duration() const { return scene_ ? scene_->animation().duration : 0; }
    double fps() const { return scene_ ? scene_->animation().fps : 24; }
    double time() const { return time_; }
    void setTime(double t);
    bool rendering() const { return rendering_; }
    double progress() const { return progress_; }
    QString status() const { return status_; }
    int frameId() const { return frameId_; }
    bool hasImage() const;
    QStringList logLines() const { return log_; }
    QStringList samples() const;
    bool isMobile() const;
    QImage image() const;
    bool denoise() const { return denoise_; }
    void setDenoise(bool on);
    bool adaptive() const { return adaptive_; }
    void setAdaptive(bool on);
    /// 0 = CPU パストレーシング, 1 = GPU パストレーシング (OpenGL)
    int renderer() const { return renderer_; }
    void setRenderer(int r);
    QString gpuInfo() const { return gpuInfo_; }
    /// GPU が使えるか調べる (画面の「GPU」を選んだとき)
    Q_INVOKABLE bool checkGpu();

    /// シーンを開く (ファイル / Qt のリソース / Android の content://)
    Q_INVOKABLE void openScene(const QUrl& url);
    /// アプリに入っているサンプルを開く
    Q_INVOKABLE void openSample(const QString& name);
    Q_INVOKABLE void reload();
    /// 0 = プレビュー, 1 = ミディアム, 2 = フル品質
    Q_INVOKABLE void render(int quality);
    Q_INVOKABLE void cancel();
    Q_INVOKABLE bool saveImage(const QUrl& url);
    /// 画像の保存先の既定 (モバイルはピクチャフォルダ)
    Q_INVOKABLE QString defaultImagePath() const;
    /// アニメーションを PNG 連番で書き出す (folder が空なら既定のフォルダ)
    Q_INVOKABLE void exportAnimation(const QUrl& folder);
    /// MP4 (H.264) で書き出す。url が空なら「ムービー」フォルダ
    Q_INVOKABLE void exportVideo(const QUrl& url);
    /// 書き出しの画質 (0 プレビュー, 1 ミディアム, 2 フル品質)
    Q_PROPERTY(int exportQuality READ exportQuality WRITE setExportQuality NOTIFY optionsChanged)
    int exportQuality() const { return exportQuality_; }
    void setExportQuality(int q);
    Q_PROPERTY(QString videoInfo READ videoInfo CONSTANT)
    Q_PROPERTY(bool hasFloor READ hasFloor NOTIFY sceneChanged)
    Q_PROPERTY(bool playing READ playing NOTIFY playingChanged)
    bool hasFloor() const;
    bool playing() const { return playing_; }
    /// カメラワークを付ける (kind は rt::CameraWork の番号)
    Q_INVOKABLE void applyCameraWork(int kind, double duration);
    /// 動きのファイル (.anim.json) を保存 / 読み込み、シーン (.json) を保存
    Q_INVOKABLE void saveMotion(const QUrl& url);
    Q_INVOKABLE void loadMotion(const QUrl& url);
    Q_INVOKABLE void saveScene(const QUrl& url);
    /// 再生 (プレビューの画質で、時刻を実時間で進めながら描き続ける) / 停止
    Q_INVOKABLE void play(bool on);
    /// 宇宙戦闘シーン (macOS 版と同じ設計・同じ乱数) をフォルダに書き出して開く。空ならドキュメント/RayTracer
    Q_INVOKABLE void generateSpaceBattle(const QUrl& folder);
    QString videoInfo() const;
    Q_INVOKABLE void clearLog();

    void appendLog(const QString& line);

signals:
    void sceneChanged();
    void timeChanged();
    void renderingChanged();
    void progressChanged();
    void statusChanged();
    void frameChanged();
    void logChanged();
    void message(const QString& text);
    void optionsChanged();
    void playingChanged();

private:
    void loadFromPath(const QString& path, const QString& displayName);
    void startJob(std::function<void()> job);
    void setStatus(const QString& s);
    void publish(const rt::Image& img);      // 描画スレッドから呼ぶ
    void finishJob(int id);
    void finishLoad(std::shared_ptr<rt::Scene> scene, const QString& err, const QString& path, const QString& name);
    int jobId_ = 0;
    bool denoise_ = true, adaptive_ = true;
    int renderer_ = 0;
    int exportQuality_ = 2;
    bool playing_ = false;
    QString motionOverlay_;       // カメラワークなどで付けた動き (リロードしても付け直す)
    QString motionOverlayPath_;
    void replaceScene(std::shared_ptr<rt::Scene> scene, const QString& summary);
    QString localPath(const QUrl& url) const;
    /// アニメーションの全フレームを描いて frame(i, 画像) に渡す
    void exportFrames(const QString& what, std::function<bool(int, const rt::Image&)> frame, std::function<bool()> done);
    QString gpuInfo_;
    /// 選んでいるレンダラで 1 枚描く (GPU が使えなければ CPU)。描画スレッドから呼ぶ
    rt::Image renderFrame(const rt::Scene& scene, const rt::RenderRequest& req,
                          const std::function<void(double, const rt::Image*)>& progress, QString* note);
    rt::RenderRequest baseRequest() const;

    std::shared_ptr<rt::Scene> scene_;
    QString scenePath_, sceneName_;
    double time_ = 0;
    bool rendering_ = false;
    double progress_ = 0;
    QString status_;
    int frameId_ = 0;
    QStringList log_;
    mutable QMutex imageMutex_;
    QImage image_;
    std::thread worker_;
    std::atomic<bool> cancel_{false};
};

/// QML の Image { source: "image://render/<番号>" } に描画結果を渡す
class RenderImageProvider : public QQuickImageProvider {
public:
    explicit RenderImageProvider(RenderController* c) : QQuickImageProvider(QQuickImageProvider::Image), c_(c) {}
    QImage requestImage(const QString&, QSize* size, const QSize&) override {
        QImage img = c_->image();
        if (size) *size = img.size();
        return img;
    }
private:
    RenderController* c_;
};
