// =====================================================================
// rt_core.h — RayTracer 共通コア (C++17) の公開 API
// Public API of the portable RayTracer core (C++17, no dependencies).
//
// macOS 版 (Swift) と同じ JSON シーンを読み、同じ考え方のパストレーサで描きます。
// Qt 版 (Windows / Linux / iPhone / iPad / Android) とコマンドライン版がこれを使います。
//
//   std::string err;
//   auto scene = rt::Scene::loadFile("full_scene.json", &err);
//   rt::Renderer r;
//   rt::Image img = r.render(*scene, rt::RenderRequest{}, nullptr, nullptr);
//   rt::writePNG("out.png", img.width, img.height, rt::toRGBA8(img, scene->settings()));
// =====================================================================
#pragma once
#include <atomic>
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace rt {

struct RenderSettings {
    int width = 800, height = 600;
    int samplesPerPixel = 64;
    int maxDepth = 50;
    double gamma = 2.2;
    std::string toneMapping = "aces";      // "none" / "reinhard" / "aces"
};

struct AnimationInfo {
    double duration = 0;                    // 0 = アニメーション無し
    double fps = 24;
};

/// 画像の読み込み (テクスチャ用)。Qt 版は QImage で用意する。
/// rgb は 0〜1 (画像の値そのまま、sRGB のまま) を width*height*3 個。成功で true。
using ImageLoader = std::function<bool(const std::string& path, int& width, int& height, std::vector<float>& rgb)>;
void setImageLoader(ImageLoader loader);

/// 画像データ (PNG / JPEG / WebP …のファイルの中身) を 8 bit RGBA に (glTF のテクスチャ用)。
/// 上の行から順に width*height*4 個。Qt 版は QImage::fromData で用意する
using ImageDecoder = std::function<bool(const std::string& bytes, int& width, int& height, std::vector<unsigned char>& rgba)>;
void setImageDecoder(ImageDecoder decoder);

/// ファイルの読み込み (シーン・メッシュ用)。Qt 版は QFile で用意する (Qt のリソース「:/...」や
/// Android の content:// 、Windows の日本語のパスも読めるように)。未設定なら標準の ifstream
using FileReader = std::function<bool(const std::string& path, std::string& data)>;
void setFileReader(FileReader reader);
bool readFileBytes(const std::string& path, std::string& data);

/// ログ (警告など) の受け取り先。既定は標準エラー出力
void setLogHandler(std::function<void(const std::string&)> handler);

class Scene {
public:
    /// .json はシーン、.gltf / .glb / .obj / .stl は床・太陽・空・カメラの一周付きのお試しシーンに置いて開く
    static std::shared_ptr<Scene> loadFile(const std::string& path, std::string* error);
    static bool isModelFile(const std::string& path);
    static std::shared_ptr<Scene> loadText(const std::string& json, const std::string& basePath, std::string* error);

    const RenderSettings& settings() const;
    AnimationInfo animation() const;
    std::size_t objectCount() const;
    std::size_t lightCount() const;
    std::size_t materialCount() const;
    /// 読み込み時の警告 (未対応の形など)
    const std::vector<std::string>& warnings() const;

    struct Impl;
    std::shared_ptr<Impl> impl;
};

enum class Quality { Preview, Medium, Full };

struct RenderRequest {
    double time = 0;                 // アニメーションの時刻 [秒]
    Quality quality = Quality::Full; // Preview = 1/4 の大きさ・4 サンプル / Medium = 1/2・16 / Full = 設定どおり
    int threads = 0;                 // 0 = CPU のコア数
    int width = 0, height = 0;       // 0 以外なら大きさを上書き
    int samplesPerPixel = 0;         // 0 以外ならサンプル数を上書き
    bool denoise = true;             // ノイズ除去 (輪郭を保つ À-Trous フィルタ)
    bool adaptive = true;            // 適応サンプリング (落ち着いた画素は早めに打ち切る。最低 16 サンプル)
};

/// 明るさの値そのまま (トーンマップ前) の画像。rgb は width*height*3 個
struct Image {
    int width = 0, height = 0;
    std::vector<float> rgb;
};

class Renderer {
public:
    /// progress(0〜1, 途中の画像 or nullptr) は描画スレッドから呼ばれる。cancel が true になると止まる
    Image render(const Scene& scene, const RenderRequest& request,
                 const std::function<void(double, const Image*)>& progress,
                 const std::atomic<bool>* cancel);
};

/// トーンマップ・ガンマをかけて 8 bit の RGBA にする
std::vector<unsigned char> toRGBA8(const Image& img, const RenderSettings& settings);

/// PNG で保存 (外部ライブラリ不要。圧縮は zlib の「無圧縮ブロック」)
bool writePNG(const std::string& path, int width, int height, const std::vector<unsigned char>& rgba);

}  // namespace rt
