// =====================================================================
// rt_internal.h — コアの内部の型 (形・材質・光源)
// Internal types of the core: shapes, materials, lights.
// =====================================================================
#pragma once
#include <memory>
#include <string>
#include <vector>
#include "rt_core.h"
#include "rt_json.h"
#include "rt_math.h"

namespace rt {

void logMessage(const std::string& m);

// ---------------------------------------------------------------- 当たり判定
struct Material;

struct Hit {
    double t = 0;
    Vec3 p, n;
    double u = 0, v = 0;
    bool front = true;
    uint32_t prim = 0;                       // 三角形の番号など (半透明の乱数用)
    const Material* mat = nullptr;
    void setFaceNormal(const Ray& r, const Vec3& outward) {
        front = r.d.dot(outward) < 0;
        n = front ? outward : -outward;
    }
};

struct AABB {
    Vec3 lo{kInf, kInf, kInf}, hi{-kInf, -kInf, -kInf};
    void grow(const Vec3& p) { lo = vmin(lo, p); hi = vmax(hi, p); }
    void grow(const AABB& b) { lo = vmin(lo, b.lo); hi = vmax(hi, b.hi); }
    Vec3 center() const { return (lo + hi) * 0.5; }
    bool valid() const { return lo.x <= hi.x; }
    bool hit(const Ray& r, const Vec3& invD, double tmin, double tmax) const {
        for (int a = 0; a < 3; ++a) {
            double t0 = (lo[a] - r.o[a]) * invD[a], t1 = (hi[a] - r.o[a]) * invD[a];
            if (t0 > t1) std::swap(t0, t1);
            tmin = t0 > tmin ? t0 : tmin;
            tmax = t1 < tmax ? t1 : tmax;
            if (tmax < tmin) return false;
        }
        return true;
    }
};

/// 三角形の受け皿 (GPU に送るため、すべての形を三角形にする)。頂点は三角形ごとに 3 つ
struct TriSink {
    std::vector<float> pos, nrm, uv;          // 3, 3, 2 個ずつ (頂点ごと)
    std::vector<const Material*> mat;         // 三角形ごと
    void add(const Mat4& M, const Mat4& Minv, const Vec3 p[3], const Vec3 n[3], const double uv2[6], const Material* m) {
        for (int k = 0; k < 3; ++k) {
            Vec3 q = M.point(p[k]);
            Vec3 nn = Minv.normalByInverse(n[k]);
            nn = nn.length2() > 1e-24 ? nn.normalized() : Vec3(0, 1, 0);
            pos.push_back((float)q.x); pos.push_back((float)q.y); pos.push_back((float)q.z);
            nrm.push_back((float)nn.x); nrm.push_back((float)nn.y); nrm.push_back((float)nn.z);
            uv.push_back((float)uv2[2 * k]); uv.push_back((float)uv2[2 * k + 1]);
        }
        mat.push_back(m);
    }
    size_t triangles() const { return mat.size(); }
};

struct Hittable {
    virtual ~Hittable() = default;
    virtual bool hit(const Ray& r, double tmin, double tmax, Hit& h) const = 0;
    virtual bool bounds(AABB& b) const = 0;   // false = 無限 (平面)
    /// 三角形に分ける (M = 置き方の行列, Minv = その逆行列)。平面は GPU 側で別に扱うので何もしない
    virtual void tessellate(TriSink&, const Mat4&, const Mat4&) const {}
};
using HittablePtr = std::shared_ptr<Hittable>;

/// 物体の BVH (中央値で 2 つに分ける)
class BVH : public Hittable {
public:
    explicit BVH(std::vector<HittablePtr> objs);
    bool hit(const Ray& r, double tmin, double tmax, Hit& h) const override;
    bool bounds(AABB& b) const override { b = box_; return true; }
    void tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const override { for (auto& o : objs_) o->tessellate(s, M, Mi); }
private:
    struct Node { AABB box; int left = -1, right = -1, first = 0, count = 0; };
    std::vector<Node> nodes_;
    std::vector<HittablePtr> objs_;
    AABB box_;
    int build(std::vector<std::pair<AABB, HittablePtr>>& items, int begin, int end);
};

/// 三角形メッシュ (OBJ / STL / 円錐 / シェルピンスキー)。三角形ごとの BVH を持つ
class TriangleMesh : public Hittable {
public:
    std::vector<Vec3> pos, nrm;          // nrm が空なら面の法線
    std::vector<double> uv;              // 2 個ずつ (空でもよい)
    std::vector<uint32_t> idx;
    const Material* mat = nullptr;
    void build();
    bool hit(const Ray& r, double tmin, double tmax, Hit& h) const override;
    bool bounds(AABB& b) const override { b = box_; return !idx.empty(); }
    void tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const override;
    size_t triangleCount() const { return idx.size() / 3; }
private:
    struct Node { AABB box; int left = -1, right = -1, first = 0, count = 0; };
    std::vector<Node> nodes_;
    std::vector<uint32_t> order_;       // 三角形の番号 (BVH の順)
    AABB box_;
    int buildNode(std::vector<AABB>& tb, std::vector<Vec3>& tc, int begin, int end);
    bool hitTri(uint32_t t, const Ray& r, double tmin, double& tbest, Hit& h) const;
};

// 形をつくる関数 (rt_geometry.cpp)
HittablePtr makeSphere(double r, const Material* m);
HittablePtr makeBox(const Vec3& lo, const Vec3& hi, const Material* m);
HittablePtr makePlane(const Vec3& point, const Vec3& normal, const Material* m);
HittablePtr makeCylinder(double r, double h, const Material* m);
HittablePtr makeTorus(double R, double r, const Material* m);
std::shared_ptr<TriangleMesh> makeCone(double r, double h, const Material* m);
HittablePtr makeSierpinski(double edge, int levels, const Material* m);
HittablePtr makeCubeFrame(double size, double bar, const Material* m);
HittablePtr makeHoledCube(double size, double holeR, const Material* m);
HittablePtr makeGear(double R, double r, int teeth, const Material* m);
HittablePtr makeSDF(const Json& node, const Vec3& half, double stepScale, const Material* m);
HittablePtr makeVoxel(const Json& cfg, const std::vector<const Material*>& palette,
                      const std::vector<std::string>& paletteChars, const Material* fallback);
HittablePtr makeTransformed(HittablePtr inner, const Mat4& m);
std::shared_ptr<TriangleMesh> loadMeshFile(const std::string& path, bool smooth, double fit, bool anchorBottom,
                                           const Material* m, std::string* error);

// ---------------------------------------------------------------- 模様・材質
/// 8 bit RGBA の画像 (glTF のテクスチャ)。上の行から順に並ぶ
struct RGBAImage {
    int w = 0, h = 0;
    std::vector<unsigned char> px;
};
/// glTF のテクスチャ参照 (画像 + 繰り返し方 + KHR_texture_transform)
struct TexRef {
    std::shared_ptr<RGBAImage> img;
    int wrapS = 0, wrapT = 0;                // 0 repeat, 1 clamp, 2 mirror
    double m[6] = {1, 0, 0, 0, 1, 0};        // u' = m0 u + m1 v + m2,  v' = m3 u + m4 v + m5
    bool nearest = false;
    explicit operator bool() const { return (bool)img; }
    /// 0〜1 の RGBA (sRGB の変換はしない)
    void sample(double u, double v, float out[4]) const;
};
float srgbToLinear(float c);
/// 画像のデータ (PNG / JPEG / WebP など) を RGBA に。setImageDecoder で渡された関数を使う
bool decodeImage(const std::string& bytes, RGBAImage& out);

/// glTF の PBR 材質 (metallic-roughness と拡張)
struct GltfMat {
    Vec3 baseColor{1, 1, 1};                 // リニア
    double baseAlpha = 1;
    TexRef baseTex;                          // sRGB
    double metallic = 1, roughness = 1;
    TexRef mrTex;                            // G = 粗さ, B = 金属度
    TexRef normalTex; double normalScale = 1;
    TexRef emissiveTex; Vec3 emissive;       // 強さ (emissive_strength) を掛けた後
    int alphaMode = 0; double cutoff = 0.5;  // 0 OPAQUE, 1 MASK, 2 BLEND
    double transmission = 0; TexRef transmissionTex;
    double ior = 1.5;
    bool tintByAlpha = false;               // BLEND + 透過: 透ける光の色を不透明度の分だけ付ける
    double clearcoat = 0, clearcoatRoughness = 0;
    bool unlit = false;
};

struct Texture {
    virtual ~Texture() = default;
    virtual Vec3 sample(double u, double v, const Vec3& p) const = 0;
};
using TexturePtr = std::shared_ptr<Texture>;
TexturePtr makeSolid(const Vec3& c);
TexturePtr makeChecker(const Vec3& a, const Vec3& b, double scale);
TexturePtr makeGrid(const Vec3& base, const Vec3& line, double spacing, double width);
TexturePtr makeImageTexture(const std::string& path, const Json& cfg);    // 読めなければ nullptr

/// 模様の中身 (GPU に送るため)
struct TexDesc {
    int type = 0;                            // 0 単色, 1 市松, 2 格子線, 3 画像
    Vec3 a, b;                               // 単色・市松の 2 色 / 格子の地と線
    double scale = 1, width = 0;             // 市松の細かさ / 格子の間隔と線の太さ
    const void* key = nullptr;               // 画像 (同じ画像を 1 回だけ送る)
    int w = 0, h = 0;
    const std::vector<float>* rgb = nullptr; // 画像の画素 (sRGB のまま 0〜1, 3 個ずつ)
    double su = 1, sv = 1, ou = 0, ov = 0;
    int wrap = 0;
};
bool describeTexture(const Texture* t, TexDesc& d);

struct Material {
    enum class Kind { Diffuse, Metal, Glass, Emissive, Phong, PBR, GLTF } kind = Kind::Diffuse;
    std::shared_ptr<const GltfMat> gltf;    // Kind::GLTF のとき
    TexturePtr albedo;
    double fuzz = 0, reflectivity = 1;      // 金属
    double ior = 1.5;                       // ガラス
    Vec3 glassColor{1, 1, 1};
    Vec3 emission{0, 0, 0};                 // 発光 (強さを掛けた後)
    Vec3 specular{0.5, 0.5, 0.5};           // Phong
    double shininess = 32, phongReflect = 0;
    TexturePtr roughness;                   // PBR (x 成分)
    double metallic = 0;

    Vec3 albedoAt(const Hit& h) const;
    /// glTF 材質の、この点での値 (地の色・不透明度・金属度・粗さ)
    void gltfAt(const Hit& h, Vec3& base, double& alpha, double& metal, double& rough) const;
    /// 切り抜き (MASK)・半透明 (BLEND) で、この点を素通りするなら true
    bool passThrough(double u, double v, uint64_t seed) const;
    bool hasAlpha() const { return gltf && gltf->alphaMode != 0; }
    bool hasNormalMap() const { return gltf && (bool)gltf->normalTex; }
    /// 法線マップで法線を曲げる (n: 外向きの法線, dpdu / dpdv: UV の向き)
    Vec3 perturbNormal(const Vec3& n, const Vec3& dpdu, const Vec3& dpdv, double u, double v) const;
    Vec3 emitted(const Hit& h) const;
    /// 次の光線の向きと、色の掛け算 (減衰)。吸収されたら false
    bool scatter(const Ray& in, const Hit& h, Rng& rng, Vec3& attenuation, Ray& out) const;
};

// ---------------------------------------------------------------- 光源
struct World;
struct LightSample { Vec3 color, dir; bool inShadow = false; };

struct Light {
    enum class Kind { Ambient, Point, Directional, Area, Spot } kind = Kind::Point;
    Vec3 color{1, 1, 1};
    double intensity = 1;
    Vec3 pos, dir{0, -1, 0};                // dir: 平行光源は「光の来る向き」、スポットは照らす向き
    double radius = 0;
    double spotAngle = 30, spotFalloff = 10;
    bool castShadows = true;
    LightSample illuminate(const Vec3& p, const World& w, Rng& rng) const;
};

// ---------------------------------------------------------------- 世界
struct Camera {
    Vec3 origin, lowerLeft, horizontal, vertical, u, v, w;
    double lensRadius = 0;
    void setup(const Vec3& pos, const Vec3& target, const Vec3& up, double fovDeg, double aperture,
               double focusDist, double aspect);
    Ray ray(double s, double t, Rng& rng) const;
};

struct Sky {
    std::string type;                       // "" = 既定の空
    Vec3 top{0.5, 0.7, 1.0}, bottom{1, 1, 1};
    double intensity = 1, lightScale = 1, fogDensity = 0;
    Vec3 background(const Vec3& dir) const;
};

struct World {
    HittablePtr bvh;                         // 大きさのある物
    std::vector<HittablePtr> unbounded;      // 無限平面
    std::vector<Light> lights;
    Sky sky;
    Camera camera;
    int maxDepth = 50;
    bool hit(const Ray& r, double tmin, double tmax, Hit& h) const;
    bool occluded(const Ray& r, double tmax) const { Hit h; return hit(r, 1e-4, tmax, h); }
};

// ノイズ除去 (rt_render.cpp)
struct Features {
    std::vector<float> normal, albedo, depth;
};
void computeFeatures(const World& w, int W, int H, int threads, Features& f);
void denoiseImage(std::vector<float>& rgb, const std::vector<float>& var, const Features& f, int W, int H, int threads);
void buildWorld(const Scene& s, double time, World& w, double aspect);
void resolveSize(const Scene& scene, const RenderRequest& req, int& W, int& H, int& spp);
// シーンの JSON から時刻 time の物体・カメラ (rt_scene.cpp)
void objectTRS(const Json& o, double time, Vec3& p, Vec3& r, Vec3& s);
void cameraAt(const Json& c, double time, Vec3& pos, Vec3& target, Vec3& up);
const Json& sceneRoot(const Scene& s);
const std::string& sceneBasePath(const Scene& s);

}  // namespace rt
