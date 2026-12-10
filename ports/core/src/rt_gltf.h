// =====================================================================
// rt_gltf.h — glTF 2.0 / GLB の読み込み (メッシュ・PBR 材質・テクスチャ・光源・カメラ・アニメーション)
// glTF 2.0 / GLB loader: meshes, PBR materials, textures, punctual lights, cameras and animations.
// =====================================================================
#pragma once
#include <memory>
#include <mutex>
#include <string>
#include <vector>
#include "rt_internal.h"

namespace rt {

class GltfAsset;

/// シーンの mesh オブジェクトに付ける設定 (JSON の "mesh": {...})
struct GltfOptions {
    double fit = 0;                      // 0 以外: 最大幅をこの値にそろえる
    bool anchorBottom = false;           // true: 底を y=0 に
    bool useFileMaterials = true;        // false: オブジェクトの材質ですべて描く
    const Material* overrideMaterial = nullptr;
    std::vector<std::string> hideNodes;  // 名前にこの文字を含むノードは読まない
    bool playAnimation = true;
    int animationIndex = 0;
    double animationSpeed = 1;
    bool loop = true;
};

/// 読み込んだ glTF に「置き方」を付けたもの。時刻ごとの形・光源・カメラを作る
class GltfInstance {
public:
    GltfInstance(std::shared_ptr<GltfAsset> asset, GltfOptions opt);
    /// 時刻 time の形 (モデルの座標。fit / anchor 済み)
    HittablePtr geometry(double time);
    /// ファイル内の光源 (toScene = オブジェクトの変換)
    void lights(double time, const Mat4& toScene, std::vector<Light>& out) const;
    /// ファイル内の最初のカメラ。無ければ false
    bool camera(double time, const Mat4& toScene, Vec3& pos, Vec3& target, Vec3& up, double& fovDeg) const;
    bool hasLights() const;
    bool hasCamera() const;
    /// 再生するアニメーションの長さ [秒] (無ければ 0)
    double clipDuration() const;
    size_t triangleCount() const { return triangles_; }
    /// fit / anchor 後の 0 秒のポーズの大きさ
    AABB bounds() const { return bounds0_; }
    /// 名前がちょうど name のノードがあるか (Sketchfab の背景板 "bg" を見つける)
    bool hasNodeNamed(const std::string& name) const;

private:
    std::shared_ptr<GltfAsset> asset_;
    GltfOptions opt_;
    Mat4 fit_;
    std::vector<char> hidden_;          // hideNodes で隠すノード (子も隠れる)
    AABB bounds0_;
    size_t triangles_ = 0;
    std::mutex mu_;
    HittablePtr staticGeom_;            // 動かないときは 1 回だけ作る
    double cachedTime_ = -1e300;
    HittablePtr cachedGeom_;
    double localTime(double time) const;
};

/// ファイルを読む (同じファイルは使い回す)。maxTextureSize より大きい画像は縮小
std::shared_ptr<GltfAsset> loadGltfAsset(const std::string& path, int maxTextureSize, std::string* error);

}  // namespace rt
