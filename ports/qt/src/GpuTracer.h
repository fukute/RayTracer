// =====================================================================
// GpuTracer.h — GPU パストレーサ (OpenGL 4.3 / OpenGL ES 3.1 のコンピュートシェーダ)
// GPU path tracer using OpenGL compute shaders (desktop GL 4.3+, GLES 3.1+ on mobile).
//
// Windows の GeForce GT 650M のような古い GPU でも動くよう、OpenGL 4.3 の機能だけを使う。
// GPU 用の専用スレッドで OpenGL を使い、描画の仕事はそのスレッドに頼んで終わるまで待つ。
// =====================================================================
#pragma once
#include <QString>
#include <QThread>
#include <atomic>
#include <functional>
#include <memory>
#include <vector>
#include "rt_core.h"

class QOffscreenSurface;
class GpuWorker;

class GpuTracer {
public:
    /// 画面のスレッドで最初に呼ぶ (OpenGL の下書き面を作るため)
    static GpuTracer& instance();

    /// 使えるか (最初の呼び出しで OpenGL を準備する)。info に GPU の名前か、使えない理由
    bool available(QString* info = nullptr);

    /// 描く。progress(サンプル数, 途中の和 or nullptr) は GPU のスレッドから呼ばれる。
    /// sums は画素ごとの vec4 (rgb の和, 明るさの 2 乗の和)。成功で true
    bool render(const rt::GpuScene& scene, int samples, const std::atomic<bool>* cancel,
                const std::function<void(int done, const std::vector<float>* sums)>& progress,
                std::vector<float>& sums, int& samplesDone, QString* error);

    ~GpuTracer();

private:
    GpuTracer();
    QThread thread_;
    QOffscreenSurface* surface_ = nullptr;
    GpuWorker* worker_ = nullptr;
};
