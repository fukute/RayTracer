// =====================================================================
// main.cpp — RayTracer Qt 版 (Windows / Linux / iPhone / iPad / Android)
// RayTracer, Qt 6 edition. The UI is Qt Quick (QML), the renderer is the portable C++ core.
// =====================================================================
#include <cstring>
#include <memory>
#include <QFile>
#include <QGuiApplication>
#include <QImage>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickWindow>
#include <QTimer>
#include "Localization.h"
#include "RenderController.h"
#include "rt_core.h"

#ifdef _WIN32
// ノート PC の 2 つの GPU (Intel + NVIDIA / AMD) のうち、性能の高い方を使うよう頼む
extern "C" {
__declspec(dllexport) unsigned long NvOptimusEnablement = 1;
__declspec(dllexport) int AmdPowerXpressRequestHighPerformance = 1;
}
#endif

int main(int argc, char* argv[]) {
    QGuiApplication app(argc, argv);
    QGuiApplication::setOrganizationName(QStringLiteral("fukute"));
    QGuiApplication::setApplicationName(QStringLiteral("RayTracer"));
    QGuiApplication::setApplicationVersion(QStringLiteral("0.1.0"));

    // コアのファイル読み込みと画像読み込みを Qt に任せる
    // (Qt のリソース「:/samples/…」、Android の content://、Windows の日本語パスも読める)
    rt::setFileReader([](const std::string& path, std::string& data) {
        QFile f(QString::fromStdString(path));
        if (!f.open(QIODevice::ReadOnly)) return false;
        const QByteArray b = f.readAll();
        data.assign(b.constData(), (size_t)b.size());
        return true;
    });
    rt::setImageLoader([](const std::string& path, int& w, int& h, std::vector<float>& rgb) {
        QImage img(QString::fromStdString(path));
        if (img.isNull()) return false;
        img = img.convertToFormat(QImage::Format_RGB888);
        w = img.width(); h = img.height();
        rgb.resize((size_t)w * h * 3);
        for (int y = 0; y < h; ++y) {
            const uchar* line = img.constScanLine(y);
            for (int x = 0; x < w * 3; ++x) rgb[(size_t)y * w * 3 + x] = line[x] / 255.0f;
        }
        return true;
    });

    // glTF のテクスチャ (PNG / JPEG / WebP …のデータ) を RGBA に。Qt の画像プラグインで展開する
    rt::setImageDecoder([](const std::string& bytes, int& w, int& h, std::vector<unsigned char>& rgba) {
        QImage img = QImage::fromData(QByteArray::fromRawData(bytes.data(), (qsizetype)bytes.size()));
        if (img.isNull()) return false;
        img = img.convertToFormat(QImage::Format_RGBA8888);
        w = img.width(); h = img.height();
        rgba.resize((size_t)w * h * 4);
        for (int y = 0; y < h; ++y) std::memcpy(&rgba[(size_t)y * w * 4], img.constScanLine(y), (size_t)w * 4);
        return true;
    });

    RenderController controller;
    rt::setLogHandler([&controller](const std::string& m) {
        const QString line = QString::fromStdString(m);
        QMetaObject::invokeMethod(&controller, [&controller, line]() { controller.appendLog(line); }, Qt::QueuedConnection);
    });

    Localization lang;
    QQmlApplicationEngine engine;
    lang.setEngine(&engine);
    lang.apply();
    engine.addImageProvider(QStringLiteral("render"), new RenderImageProvider(&controller));
    engine.rootContext()->setContextProperty(QStringLiteral("rc"), &controller);
    engine.rootContext()->setContextProperty(QStringLiteral("lang"), &lang);
    engine.load(QUrl(QStringLiteral("qrc:/qml/Main.qml")));
    if (engine.rootObjects().isEmpty()) return 1;

    // コマンドライン (デスクトップ):
    //   RayTracer scene.json                          … シーンを開く
    //   RayTracer --sample full_scene --lang en --screenshot shot.png
    //                                                 … 動作確認用: サンプルを描いて画面を保存して終了
    const QStringList args = app.arguments();
    QString shot, sample, mp4;
    int work = -1;
    bool playTest = false;
    for (int i = 1; i < args.size(); ++i) {
        const QString a = args.at(i);
        if (a == QLatin1String("--screenshot") && i + 1 < args.size()) shot = args.at(++i);
        else if (a == QLatin1String("--export-mp4") && i + 1 < args.size()) mp4 = args.at(++i);   // 確認用: 読み込み後に MP4 を書き出して終わる
        else if (a == QLatin1String("--camera-work") && i + 1 < args.size()) work = args.at(++i).toInt();   // 確認用
        else if (a == QLatin1String("--play-test")) playTest = true;
        else if (a == QLatin1String("--space-battle") && i + 1 < args.size()) controller.generateSpaceBattle(QUrl::fromLocalFile(args.at(++i)));                                           // 確認用: 3 秒再生して撮る
        else if (a == QLatin1String("--gpu")) controller.setRenderer(1);
        else if (a == QLatin1String("--cpu")) controller.setRenderer(0);
        else if (a == QLatin1String("--sample") && i + 1 < args.size()) sample = args.at(++i);
        else if (a == QLatin1String("--lang") && i + 1 < args.size()) lang.setLanguage(args.at(++i));
        else if (a == QLatin1String("--window") && i + 1 < args.size()) {      // 例: --window 390x844 (スマートフォンの大きさで確認)
            const QStringList wh = args.at(++i).split(QLatin1Char('x'));
            if (wh.size() == 2) {
                QObject* w = engine.rootObjects().first();
                w->setProperty("width", wh[0].toInt()); w->setProperty("height", wh[1].toInt());
            }
        }
        else if (!a.startsWith(QLatin1String("-"))) controller.openScene(QUrl::fromLocalFile(a));
    }
    if (!sample.isEmpty()) controller.openSample(sample);
    if (work >= 0 || playTest) {
        auto once = std::make_shared<bool>(false);
        QObject::connect(&controller, &RenderController::sceneChanged, &app, [&, once, work, playTest]() {
            if (*once || !controller.sceneLoaded()) return;
            *once = true;
            QTimer::singleShot(300, &app, [&, work, playTest]() {
                if (work >= 0) controller.applyCameraWork(work, 8);
                if (playTest) QTimer::singleShot(800, &app, [&]() {
                    controller.play(true);
                    QTimer::singleShot(3000, &app, [&]() { controller.play(false); });
                });
            });
        });
    }
    if (!mp4.isEmpty()) {
        controller.setExportQuality(0);
        auto stage = std::make_shared<int>(0);
        QObject::connect(&controller, &RenderController::renderingChanged, &app, [&, stage]() {
            if (controller.rendering()) return;
            if ((*stage)++ == 0) QTimer::singleShot(0, &app, [&]() { controller.exportVideo(QUrl::fromLocalFile(mp4)); });
            else if (*stage == 2) QTimer::singleShot(0, &app, [&]() { app.quit(); });
        });
    }
    if (!shot.isEmpty()) {
        auto* window = qobject_cast<QQuickWindow*>(engine.rootObjects().first());
        QObject::connect(&controller, &RenderController::renderingChanged, &app, [&, window]() {
            if (controller.rendering()) return;
            QTimer::singleShot(500, &app, [&, window]() {
                window->grabWindow().save(shot);
                app.quit();
            });
        });
    }
    return app.exec();
}
