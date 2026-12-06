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

// ---------------------------------------------------------------- 材質 (Swift の Material.swift と同じ規則)
Vec3 Material::albedoAt(const Hit& h) const {
    switch (kind) {
    case Kind::Glass: return glassColor;
    case Kind::Emissive: return Vec3();
    default: return albedo ? albedo->sample(h.u, h.v, h.p) : Vec3(1, 1, 1);
    }
}

Vec3 Material::emitted(const Hit&) const { return emission; }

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
