// =====================================================================
// rt_shading.cpp — 模様 (テクスチャ)・材質・光源・カメラ・空
// Textures, materials, lights, camera and sky (same rules as the Swift version).
// =====================================================================
#include <functional>
#include <fstream>
#include <iostream>
#include <sstream>
#include <map>
#include <mutex>
#include "rt_internal.h"

namespace rt {

// ---------------------------------------------------------------- ログ・画像の読み込み
static std::function<void(const std::string&)>& logHandler() {
    static std::function<void(const std::string&)> h = [](const std::string& m) { std::cerr << m << std::endl; };
    return h;
}
void setLogHandler(std::function<void(const std::string&)> h) { logHandler() = std::move(h); }
void logMessage(const std::string& m) { if (logHandler()) logHandler()(m); }

static FileReader& fileReader() { static FileReader r; return r; }
void setFileReader(FileReader reader) { fileReader() = std::move(reader); }
bool readFileBytes(const std::string& path, std::string& data) {
    if (fileReader()) return fileReader()(path, data);
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    std::ostringstream ss; ss << f.rdbuf(); data = ss.str();
    return true;
}

static ImageLoader& imageLoader() { static ImageLoader l; return l; }
void setImageLoader(ImageLoader loader) { imageLoader() = std::move(loader); }

static ImageDecoder& imageDecoder() { static ImageDecoder d; return d; }
void setImageDecoder(ImageDecoder decoder) { imageDecoder() = std::move(decoder); }
bool decodeImage(const std::string& bytes, RGBAImage& out) {
    if (!imageDecoder()) return false;
    if (!imageDecoder()(bytes, out.w, out.h, out.px)) return false;
    return out.w > 0 && out.h > 0 && out.px.size() >= (size_t)out.w * out.h * 4;
}

// ---------------------------------------------------------------- glTF のテクスチャ
float srgbToLinear(float c) {
    static float lut[256];
    static bool init = [] {
        for (int i = 0; i < 256; ++i) {
            double x = i / 255.0;
            lut[i] = (float)(x <= 0.04045 ? x / 12.92 : std::pow((x + 0.055) / 1.055, 2.4));
        }
        return true;
    }();
    (void)init;
    int i = (int)(c * 255.0f + 0.5f);
    return lut[i < 0 ? 0 : (i > 255 ? 255 : i)];
}

static inline double wrapCoord(double x, int mode) {
    if (mode == 1) return std::min(std::max(x, 0.0), 1.0);
    if (mode == 2) { double t = x - 2 * std::floor(x / 2); return t > 1 ? 2 - t : t; }
    return x - std::floor(x);
}

void TexRef::sample(double u0, double v0, float out[4]) const {
    const RGBAImage& im = *img;
    double u = m[0] * u0 + m[1] * v0 + m[2], v = m[3] * u0 + m[4] * v0 + m[5];
    u = wrapCoord(u, wrapS); v = wrapCoord(v, wrapT);
    // glTF の UV は左上が原点 (v は下向き)
    double x = u * im.w - 0.5, y = v * im.h - 0.5;
    auto texel = [&](int ix, int iy, float* c) {
        if (wrapS == 1) ix = std::min(std::max(ix, 0), im.w - 1); else ix = ((ix % im.w) + im.w) % im.w;
        if (wrapT == 1) iy = std::min(std::max(iy, 0), im.h - 1); else iy = ((iy % im.h) + im.h) % im.h;
        const unsigned char* p = &im.px[((size_t)iy * im.w + ix) * 4];
        for (int k = 0; k < 4; ++k) c[k] = p[k] / 255.0f;
    };
    if (nearest) { texel((int)std::floor(x + 0.5), (int)std::floor(y + 0.5), out); return; }
    int x0 = (int)std::floor(x), y0 = (int)std::floor(y);
    float fx = (float)(x - x0), fy = (float)(y - y0);
    float a[4], b[4], c[4], d[4];
    texel(x0, y0, a); texel(x0 + 1, y0, b); texel(x0, y0 + 1, c); texel(x0 + 1, y0 + 1, d);
    for (int k = 0; k < 4; ++k)
        out[k] = (a[k] * (1 - fx) + b[k] * fx) * (1 - fy) + (c[k] * (1 - fx) + d[k] * fx) * fy;
}

// ---------------------------------------------------------------- 模様
struct Solid : Texture {
    Vec3 c; explicit Solid(const Vec3& v) : c(v) {}
    Vec3 sample(double, double, const Vec3&) const override { return c; }
};
TexturePtr makeSolid(const Vec3& c) { return std::make_shared<Solid>(c); }

// 市松模様: 床の境目 (y=0) でも片方の色に偏らないよう、各軸の floor の偶奇で決める (Swift 版と同じ)
struct Checker : Texture {
    Vec3 a, b; double scale;
    Vec3 sample(double, double, const Vec3& p) const override {
        double s = scale / kPi;
        long long n = (long long)std::floor(p.x * s) + (long long)std::floor(p.y * s) + (long long)std::floor(p.z * s);
        return (n & 1) == 0 ? a : b;
    }
};
TexturePtr makeChecker(const Vec3& a, const Vec3& b, double scale) {
    auto t = std::make_shared<Checker>(); t->a = a; t->b = b; t->scale = scale; return t;
}

// 格子線の床 (遠くほど線を薄くしてちらつきを抑える)
struct Grid : Texture {
    Vec3 base, line; double spacing, width;
    Vec3 sample(double, double, const Vec3& p) const override {
        auto dist = [this](double x) { return std::fabs(x - std::round(x / spacing) * spacing); };
        bool on = dist(p.x) < width / 2 || dist(p.z) < width / 2;
        if (!on) return base;
        double r = std::hypot(p.x, p.z);
        double f = 1 - std::min(1.0, std::max(0.0, (r - 12) / 40));
        return base + (line - base) * f;
    }
};
TexturePtr makeGrid(const Vec3& base, const Vec3& line, double spacing, double width) {
    auto t = std::make_shared<Grid>(); t->base = base; t->line = line; t->spacing = spacing; t->width = width; return t;
}

struct ImageTex : Texture {
    int w = 0, h = 0; std::vector<float> px;
    double su = 1, sv = 1, ou = 0, ov = 0; int wrap = 0;   // 0 repeat, 1 clamp, 2 mirror
    Vec3 sample(double u, double v, const Vec3&) const override {
        if (px.empty()) return Vec3(1, 0, 1);
        double x = u * su + ou, y = v * sv + ov;
        if (wrap == 0) { x -= std::floor(x); y -= std::floor(y); }
        else if (wrap == 1) { x = std::min(std::max(x, 0.0), 1.0); y = std::min(std::max(y, 0.0), 1.0); }
        else { x = std::fabs(x - 2 * std::floor((x + 1) / 2)); y = std::fabs(y - 2 * std::floor((y + 1) / 2)); }
        int ix = std::min((int)(x * w), w - 1), iy = std::min((int)((1 - y) * h), h - 1);
        ix = std::max(ix, 0); iy = std::max(iy, 0);
        size_t i = ((size_t)iy * w + ix) * 3;
        return Vec3(px[i], px[i + 1], px[i + 2]);
    }
};
TexturePtr makeImageTexture(const std::string& path, const Json& cfg) {
    static std::mutex mu;
    static std::map<std::string, std::shared_ptr<ImageTex>> cache;   // 同じ画像は 1 回だけ読む
    std::lock_guard<std::mutex> lock(mu);
    std::string key = path + "|" + std::to_string(cfg["uvScale"][0].number(1)) + "," + std::to_string(cfg["uvScale"][1].number(1))
                      + "|" + cfg.str("wrapMode", "repeat");
    auto it = cache.find(key);
    if (it != cache.end()) return it->second;
    if (!imageLoader()) { logMessage("⚠️ Texture images are not supported in this build: " + path); return nullptr; }
    auto t = std::make_shared<ImageTex>();
    if (!imageLoader()(path, t->w, t->h, t->px) || t->w <= 0 || t->h <= 0) {
        logMessage("⚠️ Cannot load texture: " + path); return nullptr;
    }
    if (cfg["uvScale"].isArray()) { t->su = cfg["uvScale"][0].number(1); t->sv = cfg["uvScale"][1].number(1); }
    if (cfg["uvOffset"].isArray()) { t->ou = cfg["uvOffset"][0].number(0); t->ov = cfg["uvOffset"][1].number(0); }
    std::string wm = cfg.str("wrapMode", "repeat");
    t->wrap = wm == "clamp" ? 1 : (wm == "mirror" ? 2 : 0);
    cache[key] = t;
    return t;
}

bool describeTexture(const Texture* t, TexDesc& d) {
    if (!t) return false;
    if (auto s = dynamic_cast<const Solid*>(t)) { d.type = 0; d.a = s->c; return true; }
    if (auto c = dynamic_cast<const Checker*>(t)) { d.type = 1; d.a = c->a; d.b = c->b; d.scale = c->scale; return true; }
    if (auto g = dynamic_cast<const Grid*>(t)) { d.type = 2; d.a = g->base; d.b = g->line; d.scale = g->spacing; d.width = g->width; return true; }
    if (auto im = dynamic_cast<const ImageTex*>(t)) {
        d.type = 3; d.key = im; d.w = im->w; d.h = im->h; d.rgb = &im->px;
        d.su = im->su; d.sv = im->sv; d.ou = im->ou; d.ov = im->ov; d.wrap = im->wrap;
        return true;
    }
    return false;
}

// ---------------------------------------------------------------- 材質 (Swift の Material.swift と同じ規則)
void Material::gltfAt(const Hit& h, Vec3& base, double& alpha, double& metal, double& rough) const {
    const GltfMat& g = *gltf;
    base = g.baseColor; alpha = g.baseAlpha; metal = g.metallic; rough = g.roughness;
    if (g.baseTex) {
        float c[4]; g.baseTex.sample(h.u, h.v, c);
        base = base * Vec3(srgbToLinear(c[0]), srgbToLinear(c[1]), srgbToLinear(c[2]));
        alpha *= c[3];
    }
    if (g.mrTex) {
        float c[4]; g.mrTex.sample(h.u, h.v, c);
        rough *= c[1]; metal *= c[2];
    }
    rough = std::min(std::max(rough, 0.03), 1.0);
    metal = std::min(std::max(metal, 0.0), 1.0);
}

bool Material::passThrough(double u, double v, uint64_t seed) const {
    const GltfMat& g = *gltf;
    double a = g.baseAlpha;
    if (g.baseTex) { float c[4]; g.baseTex.sample(u, v, c); a *= c[3]; }
    if (g.alphaMode == 1) return a < g.cutoff;
    if (a >= 0.999) return false;
    // 半透明: 光線ごとに決まった乱数で、不透明度の割合だけ当たる
    seed ^= seed >> 33; seed *= 0xff51afd7ed558ccdull; seed ^= seed >> 33; seed *= 0xc4ceb9fe1a85ec53ull; seed ^= seed >> 33;
    return (double)(seed >> 11) * (1.0 / 9007199254740992.0) >= a;
}

Vec3 Material::perturbNormal(const Vec3& n, const Vec3& dpdu, const Vec3& dpdv, double u, double v) const {
    const GltfMat& g = *gltf;
    float c[4]; g.normalTex.sample(u, v, c);
    double x = (c[0] * 2 - 1) * g.normalScale, y = (c[1] * 2 - 1) * g.normalScale, z = c[2] * 2 - 1;
    Vec3 T = dpdu - n * n.dot(dpdu);
    if (T.length2() < 1e-20) return n;
    T = T.normalized();
    Vec3 B = n.cross(T);
    if (B.dot(-dpdv) < 0) B = -B;          // テクスチャの「上」は v が減る向き
    Vec3 r = T * x + B * y + n * std::max(z, 0.0);
    return r.length2() > 1e-20 ? r.normalized() : n;
}

Vec3 Material::albedoAt(const Hit& h) const {
    switch (kind) {
    case Kind::GLTF: { Vec3 b; double a, m, r; gltfAt(h, b, a, m, r); return b * (1 - gltf->transmission * (1 - m)); }
    case Kind::Glass: return glassColor;
    case Kind::Emissive: return Vec3();
    default: return albedo ? albedo->sample(h.u, h.v, h.p) : Vec3(1, 1, 1);
    }
}

Vec3 Material::emitted(const Hit& h) const {
    if (kind != Kind::GLTF) return emission;
    const GltfMat& g = *gltf;
    if (g.unlit) return albedoAt(h);
    Vec3 e = g.emissive;
    if (g.emissiveTex && e.length2() > 0) {
        float c[4]; g.emissiveTex.sample(h.u, h.v, c);
        e = e * Vec3(srgbToLinear(c[0]), srgbToLinear(c[1]), srgbToLinear(c[2]));
    }
    return e;
}

bool Material::scatter(const Ray& in, const Hit& h, Rng& rng, Vec3& att, Ray& out) const {
    Vec3 dir = in.d.normalized();
    switch (kind) {
    case Kind::Diffuse: {
        Vec3 s = h.n + rng.unitVector();
        if (s.length2() < 1e-16) s = h.n;
        att = albedoAt(h); out = Ray{h.p, s.normalized()};
        return true;
    }
    case Kind::Metal: {
        Vec3 r = reflect(dir, h.n);
        Vec3 d = (r + rng.inUnitSphere() * fuzz).normalized();
        if (d.dot(h.n) <= 0) return false;
        att = albedoAt(h) * reflectivity; out = Ray{h.p, d};
        return true;
    }
    case Kind::Glass: {
        double ratio = h.front ? 1.0 / ior : ior;
        double cosT = std::min(-dir.dot(h.n), 1.0), sinT = std::sqrt(std::max(0.0, 1 - cosT * cosT));
        double r0 = (1 - ratio) / (1 + ratio); r0 *= r0;
        double refl = r0 + (1 - r0) * std::pow(1 - cosT, 5);
        Vec3 d;
        if (ratio * sinT > 1.0 || rng.uniform() < refl || !refract(dir, h.n, ratio, d)) d = reflect(dir, h.n);
        att = glassColor; out = Ray{h.p, d.normalized()};
        return true;
    }
    case Kind::Emissive:
        return false;
    case Kind::Phong: {
        if (phongReflect > 0) {
            double cosT = std::max(0.0, std::min(1.0, -dir.dot(h.n)));
            double fres = phongReflect + (1 - phongReflect) * std::pow(1 - cosT, 5);
            if (rng.uniform() < fres) { att = Vec3(1, 1, 1); out = Ray{h.p, reflect(dir, h.n)}; return true; }
        }
        Vec3 d = (h.n + rng.inUnitSphere()).normalized();
        att = albedoAt(h); out = Ray{h.p, d};
        return true;
    }
    case Kind::PBR: {
        Vec3 col = albedoAt(h);
        double rough = roughness ? roughness->sample(h.u, h.v, h.p).x : 0.5;
        if (metallic > 0.5) {
            Vec3 d = reflect(dir, h.n) + rng.inUnitSphere() * rough;
            if (d.dot(h.n) <= 0) return false;
            att = col; out = Ray{h.p, d.normalized()};
            return true;
        }
        att = col; out = Ray{h.p, (h.n + rng.unitVector()).normalized()};
        return true;
    }
    case Kind::GLTF: {
        const GltfMat& g = *gltf;
        if (g.unlit) return false;
        Vec3 base; double alpha, metal, rough;
        gltfAt(h, base, alpha, metal, rough);
        double cosT = std::max(0.0, std::min(1.0, -dir.dot(h.n)));
        double fres = std::pow(1 - cosT, 5);
        // クリアコート: 表面の透明な膜で鏡のように反射
        if (g.clearcoat > 0 && rng.uniform() < g.clearcoat * (0.04 + 0.96 * fres)) {
            Vec3 d = reflect(dir, h.n) + rng.inUnitSphere() * (g.clearcoatRoughness * g.clearcoatRoughness);
            if (d.dot(h.n) <= 0) d = reflect(dir, h.n);
            att = Vec3(1, 1, 1); out = Ray{h.p, d.normalized()};
            return true;
        }
        // 透過 (KHR_materials_transmission): ガラスのように屈折
        double trans = g.transmission;
        if (g.transmissionTex) { float c[4]; g.transmissionTex.sample(h.u, h.v, c); trans *= c[0]; }
        trans *= (1 - metal);
        if (trans > 0 && rng.uniform() < trans) {
            double ratio = h.front ? 1.0 / g.ior : g.ior;
            double sinT = std::sqrt(std::max(0.0, 1 - cosT * cosT));
            double r0 = (1 - ratio) / (1 + ratio); r0 *= r0;
            double refl = r0 + (1 - r0) * fres;
            Vec3 d;
            if (ratio * sinT > 1.0 || rng.uniform() < refl || !refract(dir, h.n, ratio, d)) d = reflect(dir, h.n);
            d = d + rng.inUnitSphere() * (rough * rough * 0.5);
            att = g.tintByAlpha ? Vec3(1, 1, 1) * (1 - alpha) + base * alpha : base;
            out = Ray{h.p, d.normalized()};
            return true;
        }
        // 鏡面か拡散かを確率で選ぶ (金属は鏡面だけ、非金属は斜めほど鏡面が増える)
        double F = 0.04 + 0.96 * fres;
        double ps = metal + (1 - metal) * F;
        if (rng.uniform() < ps) {
            Vec3 d = reflect(dir, h.n) + rng.inUnitSphere() * (rough * rough);
            if (d.dot(h.n) <= 0) return false;
            att = (base * metal + Vec3(1, 1, 1) * ((1 - metal) * F)) / ps;
            out = Ray{h.p, d.normalized()};
            return true;
        }
        att = base; out = Ray{h.p, (h.n + rng.unitVector()).normalized()};
        return true;
    }
    }
    return false;
}

// ---------------------------------------------------------------- 光源 (Swift の Light.swift と同じ)
LightSample Light::illuminate(const Vec3& p, const World& w, Rng& rng) const {
    LightSample s;
    switch (kind) {
    case Kind::Ambient:
        s.color = color * intensity; s.dir = Vec3(0, 1, 0);
        return s;
    case Kind::Point: {
        if (castShadows) {
            int ns = radius > 0 ? 4 : 1, blocked = 0;
            for (int i = 0; i < ns; ++i) {
                Vec3 lp = pos + (radius > 0 ? rng.inUnitSphere() * radius : Vec3());
                Vec3 sd = (lp - p).normalized();
                if (w.occluded(Ray{p + sd * 1e-4, sd}, (lp - p).length() - 1e-4)) ++blocked;
            }
            s.inShadow = blocked == ns;
        }
        Vec3 d = pos - p;
        double dist = d.length();
        s.dir = d / dist;
        s.color = color * (intensity / (dist * dist + 1e-6));
        return s;
    }
    case Kind::Directional: {
        Vec3 L = dir.normalized();                      // 光の来る向き
        s.dir = L;
        if (castShadows) {
            int ns = radius > 0 ? 8 : 1, blocked = 0;
            for (int i = 0; i < ns; ++i) {
                Vec3 ld = (L + (radius > 0 ? rng.inUnitSphere() * radius : Vec3())).normalized();
                if (w.occluded(Ray{p + ld * 1e-4, ld}, 1e10)) ++blocked;
            }
            s.inShadow = blocked == ns;
            s.color = color * intensity * (1.0 - (double)blocked / ns);
            return s;
        }
        s.color = color * intensity;
        return s;
    }
    case Kind::Area: {
        // 下向きの正方形 (半サイズ radius)。4 点を調べて平均する
        Vec3 total; int blocked = 0; const int ns = 4;
        for (int i = 0; i < ns; ++i) {
            Vec3 lp = pos + Vec3(rng.range(-1, 1) * radius, 0, rng.range(-1, 1) * radius);
            Vec3 d = lp - p; double dist = d.length(); Vec3 dn = d / dist;
            if (castShadows && w.occluded(Ray{p + dn * 1e-4, dn}, dist - 1e-4)) { ++blocked; continue; }
            double nDotL = std::max(0.0, Vec3(0, -1, 0).dot(-dn));
            total += color * (intensity / (dist * dist + 1e-6) * nDotL);
        }
        s.color = total / ns; s.dir = (pos - p).normalized(); s.inShadow = blocked == ns;
        return s;
    }
    case Kind::Spot: {
        Vec3 d = pos - p; double dist = d.length(); Vec3 L = d / dist;
        s.dir = L;
        double cosA = (-L).dot(dir.normalized());
        double cosHalf = std::cos(spotAngle * kPi / 180), cosFall = std::cos((spotAngle + spotFalloff) * kPi / 180);
        if (cosA <= cosFall) { s.inShadow = true; return s; }
        double f = std::min((cosA - cosFall) / (cosHalf - cosFall), 1.0);
        s.color = color * (intensity * f / (dist * dist + 1e-6));
        if (castShadows && w.occluded(Ray{p + L * 1e-4, L}, dist - 1e-4)) s.inShadow = true;
        return s;
    }
    }
    return s;
}

// ---------------------------------------------------------------- カメラ
void Camera::setup(const Vec3& pos, const Vec3& target, const Vec3& up, double fovDeg, double aperture,
                   double focusDist, double aspect) {
    double h = std::tan(fovDeg * kPi / 180 / 2);
    double vh = 2 * h, vw = aspect * vh;
    w = (pos - target).normalized();
    u = up.cross(w).normalized();
    if (u.length2() < 1e-12) u = Vec3(1, 0, 0);
    v = w.cross(u);
    origin = pos;
    horizontal = u * (focusDist * vw);
    vertical = v * (focusDist * vh);
    lowerLeft = origin - horizontal / 2 - vertical / 2 - w * focusDist;
    lensRadius = aperture / 2;
}

Ray Camera::ray(double s, double t, Rng& rng) const {
    Vec3 off;
    if (lensRadius > 0) { Vec3 rd = rng.inUnitDisk() * lensRadius; off = u * rd.x + v * rd.y; }
    return Ray{origin + off, (lowerLeft + horizontal * s + vertical * t - origin - off).normalized()};
}

// ---------------------------------------------------------------- 空
Vec3 Sky::background(const Vec3& dIn) const {
    Vec3 d = dIn.normalized();
    double t = 0.5 * (d.y + 1.0);
    if (type == "color") return top * intensity;
    if (type == "gradient") return (bottom * (1 - t) + top * t) * intensity;
    if (type == "procedural") {
        Vec3 sunDir = Vec3(0.5, 0.9, 0.2).normalized();
        double sd = std::max(0.0, d.dot(sunDir));
        Vec3 sun = Vec3(1.0, 0.95, 0.85) * (std::pow(sd, 256) * 20.0);
        Vec3 glow = Vec3(1.0, 0.8, 0.5) * (std::pow(sd, 8) * 0.5);
        Vec3 sky = d.y >= 0 ? Vec3(0.6, 0.8, 1.0) * (1 - d.y) + Vec3(0.15, 0.35, 0.75) * d.y
                            : Vec3(0.6, 0.8, 1.0) * (1 + d.y) + Vec3(0.8, 0.75, 0.7) * (-d.y);
        return (sky + sun + glow) * intensity;
    }
    return Vec3(1, 1, 1) * (1 - t) + Vec3(0.5, 0.7, 1.0) * t;
}

bool World::hit(const Ray& r, double tmin, double tmax, Hit& h) const {
    bool any = false;
    if (bvh && bvh->hit(r, tmin, tmax, h)) { any = true; tmax = h.t; }
    for (auto& u : unbounded) if (u->hit(r, tmin, tmax, h)) { any = true; tmax = h.t; }
    return any;
}

}  // namespace rt
