// =====================================================================
// rt_motion.cpp — カメラワークの自動生成と、動きのファイル (.anim.json) の読み書き
// Camera-work generation (port of CameraWork.swift) and motion files (.anim.json, same format as
// AnimClip.swift: tracks with target / path / interpolation / times / values).
// =====================================================================
#include <algorithm>
#include <cmath>
#include <map>
#include "rt_internal.h"

namespace rt {
namespace motion {

static Vec3 jv(const Json& a, const Vec3& d) {
    if (!a.isArray() || a.size() < 3) return d;
    return Vec3(a[0].number(d.x), a[1].number(d.y), a[2].number(d.z));
}
static Json jvec(const Vec3& v) {
    auto r = [](double x) { return std::round(x * 1e5) / 1e5; };   // ファイルを読みやすく
    return Json::vec(r(v.x), r(v.y), r(v.z));
}
static std::shared_ptr<Scene> rebuild(const Scene& s, const Json& root, std::string* error) {
    return Scene::loadText(root.dump(1), sceneBasePath(s), error);
}

bool hasFloor(const Scene& scene) {
    for (auto& o : sceneRoot(scene)["objects"].array())
        if (o.str("type") == "plane" && o.flag("visible", true)) return true;
    return false;
}

std::string sceneText(const Scene& scene) { return sceneRoot(scene).dump(2); }

// ---------------------------------------------------------------- カメラワーク
namespace {
struct SplitMix {
    uint64_t state;
    double next() {
        state += 0x9E3779B97F4A7C15ull;
        uint64_t z = state;
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
        z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
        z ^= z >> 31;
        return (double)(z >> 11) / 9007199254740992.0;
    }
};
Vec3 catmull(const std::vector<Vec3>& pts, double u) {
    if (pts.size() < 2) return pts.empty() ? Vec3() : pts[0];
    double segs = (double)(pts.size() - 1), x = std::min(std::max(u, 0.0), 1.0) * segs;
    size_t i = std::min((size_t)x, pts.size() - 2);
    double t = x - (double)i, t2 = t * t, t3 = t2 * t;
    const Vec3& p0 = pts[i ? i - 1 : 0]; const Vec3& p1 = pts[i]; const Vec3& p2 = pts[i + 1];
    const Vec3& p3 = pts[std::min(i + 2, pts.size() - 1)];
    return (p1 * 2 + (p2 - p0) * t + (p0 * 2 - p1 * 5 + p2 * 4 - p3) * t2 + (p1 * 3 - p0 - p2 * 3 + p3) * t3) * 0.5;
}
}  // namespace

std::shared_ptr<Scene> applyCameraWork(const Scene& scene, CameraWork work, double duration, double fps,
                                       uint64_t seed, std::string* summary, std::string* error) {
    Json root = sceneRoot(scene);
    duration = std::max(0.5, duration);
    if (fps <= 0) fps = 24;
    const bool noFloor = work == CameraWork::Sphere || work == CameraWork::Tumble;
    const bool moves = work != CameraWork::Spin;
    const bool spins = work == CameraWork::Spin || work == CameraWork::OrbitSpin || work == CameraWork::Dynamic || work == CameraWork::Tumble;

    Json& anim = root.at("animation");
    if (!anim.isObject()) anim = Json::object();
    anim.set("duration", Json::of(duration));
    anim.set("fps", Json::of(fps));

    std::string sum;
    Json& objs = root.at("objects");
    // 床の高さ (カメラがもぐらないように) と、全方向の動きでは床を隠す
    double floorY = -1e300; int hidden = 0;
    for (auto& o : objs.items()) {
        if (o.str("type") != "plane" || !o.flag("visible", true)) continue;
        if (noFloor) { o.set("visible", Json::of(false)); ++hidden; continue; }
        Vec3 p, r, s; objectTRS(o, 0, p, r, s);
        floorY = std::max(floorY, p.y);
    }

    if (moves) {
        Vec3 eye, center, up0;
        cameraAt(root["camera"], 0, eye, center, up0);
        double dx = eye.x - center.x, dz = eye.z - center.z;
        double r0 = std::max(0.5, std::sqrt(dx * dx + dz * dz));
        double h0 = eye.y - center.y, a0 = std::atan2(dx, dz);
        double kps = noFloor ? 4 : 2;     // キーは 0.5 秒ごと (全方向は 0.25 秒ごと)
        int n = std::max(12, (int)std::lround(duration * kps));
        double minY = noFloor || floorY < -1e299 ? -1e300 : floorY + 0.12 * r0;
        double dist0 = std::max(0.5, (eye - center).length());
        double e0 = std::asin(std::max(-1.0, std::min(1.0, h0 / dist0)));
        double cy = center.y;
        SplitMix rng{seed ? seed : 0x1234567ull};
        std::vector<Vec3> way;
        if (work == CameraWork::Random) {
            double a = a0, dir = rng.next() < 0.5 ? -1 : 1;
            way.push_back(Vec3(a, r0, h0));
            for (int i = 0; i < 5; ++i) {
                a += dir * (0.5 + rng.next() * 1.1);
                way.push_back(Vec3(a, r0 * (0.55 + rng.next() * 0.85), r0 * (0.05 + rng.next() * 1.15)));
            }
        }
        auto smooth = [](double x) { return x * x * (3 - 2 * x); };
        Json keys = Json::list();
        for (int k = 0; k <= n; ++k) {
            double u = (double)k / n;
            Vec3 pos, tgt, up(0, 1, 0);
            if (noFloor) {
                // 横に 1 周しながら縦にも 1 周 (宙返りは 2 周)。「上」の向きも縦の回転に合わせて回す
                double turns = work == CameraWork::Tumble ? 2 : 1;
                double a = a0 + 2 * kPi * u, e = e0 + 2 * kPi * turns * u;
                double s2 = std::sin(2 * kPi * u);
                double d = work == CameraWork::Tumble ? dist0 * (1 - 0.25 * s2 * s2) : dist0;
                Vec3 dir(std::cos(e) * std::sin(a), std::sin(e), std::cos(e) * std::cos(a));
                up = Vec3(-std::sin(e) * std::sin(a), std::cos(e), -std::sin(e) * std::cos(a));
                pos = center + dir * d; tgt = center;
            } else {
                double a = a0, r = r0, y = cy + h0, ty = cy;
                switch (work) {
                case CameraWork::Dynamic: {
                    a = a0 + 2 * kPi * (u - 0.06 * std::sin(2 * kPi * u));
                    r = r0 * (1 - 0.35 * (1 - std::cos(4 * kPi * u)) / 2);
                    double h = std::max(std::fabs(h0), 0.3 * r0);
                    y = cy + h0 + h * 0.9 * std::sin(2 * kPi * u);
                    ty = cy + 0.12 * r0 * std::sin(2 * kPi * u);
                    break;
                }
                case CameraWork::Spiral: {
                    double s = smooth(u);
                    y = cy + r0 * (0.05 + 1.0 * s);
                    a = a0 + 3 * kPi * u; r = r0 * (1.15 - 0.45 * s);
                    break;
                }
                case CameraWork::Flyby: {
                    double s = 2 * u - 1, h = std::max(std::fabs(h0), 0.25 * r0);
                    a = a0 + 1.4 * s; r = r0 * (0.5 + 0.9 * s * s); y = cy + h * (0.45 + 0.6 * s * s);
                    break;
                }
                case CameraWork::Random: {
                    Vec3 p = catmull(way, u);
                    a = p.x; r = std::max(0.35 * r0, p.y); y = cy + p.z;
                    break;
                }
                default:    // 一周
                    a = a0 + 2 * kPi * u;
                }
                pos = Vec3(center.x + r * std::sin(a), std::max(minY, y), center.z + r * std::cos(a));
                tgt = Vec3(center.x, ty, center.z);
            }
            Json key = Json::object();
            key.set("time", Json::of(std::round(duration * u * 1e4) / 1e4));
            key.set("position", jvec(pos));
            key.set("target", jvec(tgt));
            if (noFloor) key.set("up", jvec(up));
            keys.push(std::move(key));
        }
        Json& cam = root.at("camera");
        Json ca = Json::object();
        ca.set("interpolation", Json::of("catmullrom"));
        ca.set("keyframes", std::move(keys));
        cam.set("animation", std::move(ca));
        static const char* names[] = {"orbit", "spin", "orbit + spin", "dynamic", "rising spiral", "fly-by", "random", "full sphere 360°", "loop + orbit"};
        sum += std::string("camera: ") + names[(int)work];
    }
    if (spins) {
        int count = 0;
        for (auto& o : objs.items()) {
            if (o.str("type") == "plane" || !o.flag("visible", true)) continue;
            Vec3 p, r, s; objectTRS(o, 0, p, r, s);
            Json a = Json::object();
            a.set("interpolation", Json::of("linear"));
            Json ks = Json::list();
            Json k0 = Json::object(); k0.set("time", Json::of(0.0)); k0.set("rotation", jvec(r));
            Json k1 = Json::object(); k1.set("time", Json::of(duration)); k1.set("rotation", jvec(r + Vec3(0, 360, 0)));
            ks.push(std::move(k0)); ks.push(std::move(k1));
            a.set("keyframes", std::move(ks));
            o.set("animation", std::move(a));
            ++count;
        }
        sum += (sum.empty() ? "" : " / ") + std::to_string(count) + " objects spin";
    }
    if (hidden) sum += " / floor hidden";
    char b[32]; std::snprintf(b, sizeof b, " (%.0f s)", duration);
    sum += b;
    if (summary) *summary = sum;
    return rebuild(scene, root, error);
}

// ---------------------------------------------------------------- 動きのファイル (.anim.json)
namespace {
// 回転: オイラー角 [度] (R = Ry·Rx·Rz) ⇔ クォータニオン (x, y, z, w)
void eulerToQuat(const Vec3& deg, double q[4]) {
    Mat4 m = trsMatrix(Vec3(), deg, Vec3(1, 1, 1));
    double tr = m.m[0][0] + m.m[1][1] + m.m[2][2];
    if (tr > 0) {
        double s = std::sqrt(tr + 1.0) * 2;
        q[3] = 0.25 * s; q[0] = (m.m[2][1] - m.m[1][2]) / s; q[1] = (m.m[0][2] - m.m[2][0]) / s; q[2] = (m.m[1][0] - m.m[0][1]) / s;
    } else if (m.m[0][0] > m.m[1][1] && m.m[0][0] > m.m[2][2]) {
        double s = std::sqrt(1.0 + m.m[0][0] - m.m[1][1] - m.m[2][2]) * 2;
        q[3] = (m.m[2][1] - m.m[1][2]) / s; q[0] = 0.25 * s; q[1] = (m.m[0][1] + m.m[1][0]) / s; q[2] = (m.m[0][2] + m.m[2][0]) / s;
    } else if (m.m[1][1] > m.m[2][2]) {
        double s = std::sqrt(1.0 + m.m[1][1] - m.m[0][0] - m.m[2][2]) * 2;
        q[3] = (m.m[0][2] - m.m[2][0]) / s; q[0] = (m.m[0][1] + m.m[1][0]) / s; q[1] = 0.25 * s; q[2] = (m.m[1][2] + m.m[2][1]) / s;
    } else {
        double s = std::sqrt(1.0 + m.m[2][2] - m.m[0][0] - m.m[1][1]) * 2;
        q[3] = (m.m[1][0] - m.m[0][1]) / s; q[0] = (m.m[0][2] + m.m[2][0]) / s; q[1] = (m.m[1][2] + m.m[2][1]) / s; q[2] = 0.25 * s;
    }
}
Vec3 quatToEuler(const double q0[4]) {
    double x = q0[0], y = q0[1], z = q0[2], w = q0[3];
    double n = std::sqrt(x * x + y * y + z * z + w * w);
    if (n > 1e-12) { x /= n; y /= n; z /= n; w /= n; }
    double m02 = 2 * (x * z + y * w), m12 = 2 * (y * z - x * w), m22 = 1 - 2 * (x * x + y * y);
    double m10 = 2 * (x * y + z * w), m11 = 1 - 2 * (x * x + z * z);
    double rx = std::asin(std::max(-1.0, std::min(1.0, -m12)));
    double ry = std::atan2(m02, m22), rz = std::atan2(m10, m11);
    return Vec3(rx, ry, rz) * (180 / kPi);
}
Vec3 unwrap(Vec3 e, const Vec3& near) {
    for (int k = 0; k < 3; ++k) {
        while (e[k] - near[k] > 180) e[k] -= 360;
        while (e[k] - near[k] < -180) e[k] += 360;
    }
    return e;
}

struct Track {
    std::string kind, name; int index = -1;
    std::string path, interp = "LINEAR";
    std::vector<double> times;
    std::vector<std::vector<double>> values;

    std::vector<double> sample(double t) const {
        if (values.empty()) return {};
        if (times.size() < 2 || t <= times[0]) return values[0];
        if (t >= times.back()) return values.back();
        size_t k = 0;
        while (k + 1 < times.size() && times[k + 1] < t) ++k;
        double a = (t - times[k]) / std::max(times[k + 1] - times[k], 1e-12);
        const auto& v0 = values[k]; const auto& v1 = values[k + 1];
        size_t nc = std::min(v0.size(), v1.size());
        if (interp == "STEP") return v0;
        if (interp == "SMOOTH") a = a * a * (3 - 2 * a);
        if (interp == "CATMULLROM" && path != "rotation") {
            const auto& p0 = values[k ? k - 1 : 0]; const auto& p3 = values[std::min(k + 2, values.size() - 1)];
            std::vector<double> o(nc);
            for (size_t j = 0; j < nc && j < p0.size() && j < p3.size(); ++j)
                o[j] = 0.5 * (2 * v0[j] + (v1[j] - p0[j]) * a + (2 * p0[j] - 5 * v0[j] + 4 * v1[j] - p3[j]) * a * a
                              + (3 * v0[j] - p0[j] - 3 * v1[j] + p3[j]) * a * a * a);
            return o;
        }
        if (path == "rotation" && nc == 4) {
            double q1[4] = {v1[0], v1[1], v1[2], v1[3]}, d = 0;
            for (int j = 0; j < 4; ++j) d += v0[j] * q1[j];
            if (d < 0) { d = -d; for (double& v : q1) v = -v; }
            double w0 = 1 - a, w1 = a;
            if (d < 0.9995) { double th = std::acos(std::min(d, 1.0)), st = std::sin(th); w0 = std::sin((1 - a) * th) / st; w1 = std::sin(a * th) / st; }
            std::vector<double> o(4);
            double l = 0;
            for (int j = 0; j < 4; ++j) { o[j] = v0[j] * w0 + q1[j] * w1; l += o[j] * o[j]; }
            l = std::sqrt(l); if (l > 1e-12) for (double& v : o) v /= l;
            return o;
        }
        std::vector<double> o(nc);
        for (size_t j = 0; j < nc; ++j) o[j] = v0[j] + (v1[j] - v0[j]) * a;
        return o;
    }
};

std::string interpName(const std::string& jsonName) {
    if (jsonName == "linear") return "LINEAR";
    if (jsonName == "catmullrom") return "CATMULLROM";
    return "SMOOTH";
}
std::string jsonInterp(const std::string& n) {
    if (n == "LINEAR" || n == "STEP") return "linear";
    if (n == "CATMULLROM") return "catmullrom";
    return "smooth";
}
std::string objectName(const Json& o, size_t i) {
    std::string n = o.str("name");
    return n.empty() ? o.str("type") + std::to_string(i) : n;
}
Json trackJson(const Track& t) {
    Json j = Json::object();
    Json tg = Json::object();
    tg.set("kind", Json::of(t.kind));
    tg.set("name", Json::of(t.name));
    if (t.index >= 0) tg.set("index", Json::of((double)t.index));
    j.set("target", std::move(tg));
    j.set("path", Json::of(t.path));
    j.set("interpolation", Json::of(t.interp));
    Json ts = Json::list(), vs = Json::list();
    for (double x : t.times) ts.push(Json::of(std::round(x * 1e6) / 1e6));
    for (auto& v : t.values) { Json a = Json::list(); for (double x : v) a.push(Json::of(std::round(x * 1e6) / 1e6)); vs.push(std::move(a)); }
    j.set("times", std::move(ts));
    j.set("values", std::move(vs));
    return j;
}
}  // namespace

std::string exportMotion(const Scene& scene, const std::string& name) {
    const Json& root = sceneRoot(scene);
    std::vector<Track> tracks;
    const Json& objs = root["objects"];
    for (size_t i = 0; i < objs.size(); ++i) {
        const Json& an = objs[i]["animation"];
        if (!an.isObject() || an["keyframes"].size() == 0) continue;
        std::string ip = interpName(an.str("interpolation", "smooth"));
        std::vector<const Json*> ks;
        for (auto& k : an["keyframes"].array()) ks.push_back(&k);
        std::stable_sort(ks.begin(), ks.end(), [](const Json* a, const Json* b) { return a->num("time", 0) < b->num("time", 0); });
        auto make = [&](const char* key, const char* path) {
            Track t; t.kind = "object"; t.name = objectName(objs[i], i); t.index = (int)i; t.path = path; t.interp = ip;
            for (auto* k : ks) if ((*k)[key].isArray()) {
                Vec3 v = jv((*k)[key], Vec3());
                t.times.push_back(k->num("time", 0)); t.values.push_back({v.x, v.y, v.z});
            }
            return t;
        };
        Track tr = make("position", "translation"), sc = make("scale", "scale"), eu = make("rotation", "eulerRotation");
        if (!tr.times.empty()) tracks.push_back(tr);
        if (!sc.times.empty()) tracks.push_back(sc);
        if (!eu.times.empty()) {
            // glTF でも使えるよう、15° 以内ごとに区切ったクォータニオンも入れる
            Track q = eu; q.path = "rotation"; q.interp = "LINEAR"; q.times.clear(); q.values.clear();
            Track e2 = eu; e2.path = "translation";   // 補間の計算用 (3 成分)
            q.times.push_back(eu.times[0]);
            for (size_t k = 0; k + 1 < eu.times.size(); ++k) {
                double diff = 0;
                for (int c = 0; c < 3; ++c) diff = std::max(diff, std::fabs(eu.values[k + 1][c] - eu.values[k][c]));
                int nseg = std::max(ip == "LINEAR" ? 1 : 8, (int)std::ceil(diff / 15));
                for (int s = 1; s <= nseg; ++s) q.times.push_back(eu.times[k] + (eu.times[k + 1] - eu.times[k]) * s / nseg);
            }
            for (double t : q.times) {
                auto e = e2.sample(t);
                double qq[4]; eulerToQuat(Vec3(e[0], e[1], e[2]), qq);
                q.values.push_back({qq[0], qq[1], qq[2], qq[3]});
            }
            tracks.push_back(q);
            tracks.push_back(eu);
        }
    }
    const Json& ca = root["camera"]["animation"];
    if (ca.isObject() && ca["keyframes"].size() > 0) {
        std::string ip = interpName(ca.str("interpolation", "smooth"));
        Track tr, tg, up; bool anyUp = false;
        for (Track* t : {&tr, &tg, &up}) { t->kind = "camera"; t->name = "camera"; t->interp = ip; }
        tr.path = "translation"; tg.path = "target"; up.path = "up";
        Vec3 up0 = jv(root["camera"]["up"], Vec3(0, 1, 0)), tg0 = jv(root["camera"]["target"], Vec3());
        for (auto& k : ca["keyframes"].array()) {
            double t = k.num("time", 0);
            Vec3 p = jv(k["position"], Vec3()), g = jv(k["target"], tg0), u = jv(k["up"], up0);
            anyUp |= k["up"].isArray();
            tr.times.push_back(t); tr.values.push_back({p.x, p.y, p.z});
            tg.times.push_back(t); tg.values.push_back({g.x, g.y, g.z});
            up.times.push_back(t); up.values.push_back({u.x, u.y, u.z});
        }
        tracks.push_back(tr); tracks.push_back(tg);
        if (anyUp) tracks.push_back(up);
    }
    const Json& lights = root["lights"];
    for (size_t i = 0; i < lights.size(); ++i) {
        Track t; t.kind = "light"; t.name = "light" + std::to_string(i); t.index = (int)i; t.path = "translation"; t.interp = "SMOOTH";
        for (auto& k : lights[i]["animation"]["keyframes"].array()) {
            if (!k["position"].isArray()) continue;
            Vec3 p = jv(k["position"], Vec3());
            t.times.push_back(k.num("time", 0)); t.values.push_back({p.x, p.y, p.z});
        }
        if (!t.times.empty()) tracks.push_back(t);
    }
    if (tracks.empty()) return std::string();
    double last = 0;
    for (auto& t : tracks) if (!t.times.empty()) last = std::max(last, t.times.back());
    Json out = Json::object();
    out.set("format", Json::of("raytracer-animation"));
    out.set("version", Json::of(1.0));
    out.set("name", Json::of(name));
    out.set("duration", Json::of(root["animation"].num("duration", last)));
    out.set("fps", Json::of(root["animation"].num("fps", 24)));
    Json ts = Json::list();
    for (auto& t : tracks) ts.push(trackJson(t));
    out.set("tracks", std::move(ts));
    return out.dump(1);
}

std::shared_ptr<Scene> applyMotion(const Scene& scene, const std::string& text, std::string* summary, std::string* error) {
    std::string perr;
    Json clip = Json::parse(text, &perr);
    if (!clip.isObject() || !clip["tracks"].isArray()) { if (error) *error = "not a motion file (.anim.json): " + perr; return nullptr; }
    double fps = clip.num("fps", 24);
    std::vector<Track> tracks;
    for (auto& j : clip["tracks"].array()) {
        Track t;
        t.kind = j["target"].str("kind"); t.name = j["target"].str("name"); t.index = j["target"].integer("index", -1);
        t.path = j.str("path"); t.interp = j.str("interpolation", "LINEAR");
        for (auto& x : j["times"].array()) t.times.push_back(x.number(0));
        for (auto& v : j["values"].array()) { std::vector<double> o; for (auto& x : v.array()) o.push_back(x.number(0)); t.values.push_back(o); }
        if (t.times.size() != t.values.size() || t.times.empty()) continue;
        tracks.push_back(std::move(t));
    }
    Json root = sceneRoot(scene);
    Json& objs = root.at("objects");
    int applied = 0; std::vector<std::string> missing;
    // 対象ごとにまとめる
    std::vector<std::pair<std::string, std::string>> targets;   // kind, name
    std::map<std::pair<std::string, std::string>, int> targetIndex;
    for (auto& t : tracks) {
        auto key = std::make_pair(t.kind, t.name);
        if (!targetIndex.count(key)) { targetIndex[key] = t.index; targets.push_back(key); }
    }
    auto find = [&](const std::pair<std::string, std::string>& tg, const char* path) -> const Track* {
        for (auto& t : tracks) if (t.kind == tg.first && t.name == tg.second && t.path == path) return &t;
        return nullptr;
    };
    auto sameTimes = [](const std::vector<const Track*>& ts) {
        for (auto* t : ts) if (t->times != ts[0]->times || t->interp != ts[0]->interp) return false;
        return true;
    };
    auto resample = [&](const std::vector<const Track*>& ts) {
        double a = 1e300, b = -1e300;
        for (auto* t : ts) { a = std::min(a, t->times.front()); b = std::max(b, t->times.back()); }
        int n = std::max(1, (int)std::ceil((b - a) * std::max(fps, 1.0)));
        std::vector<double> out;
        for (int i = 0; i <= n; ++i) out.push_back(a + (b - a) * i / n);
        return out;
    };
    for (auto& tg : targets) {
        const std::string& kind = tg.first;
        if (kind == "object" || kind == "node") {
            int oi = -1;
            for (size_t i = 0; i < objs.size(); ++i) if (objectName(objs[i], i) == tg.second) { oi = (int)i; break; }
            int idx = targetIndex[tg];
            if (oi < 0 && kind == "object" && idx >= 0 && idx < (int)objs.size()) oi = idx;
            if (oi < 0) { missing.push_back(tg.second); continue; }
            const Track* tr = find(tg, "translation"); const Track* sc = find(tg, "scale");
            const Track* er = find(tg, "eulerRotation"); const Track* ro = er ? nullptr : find(tg, "rotation");
            std::vector<const Track*> present;
            for (auto* t : {tr, er, ro, sc}) if (t) present.push_back(t);
            if (present.empty()) continue;
            bool same = sameTimes(present);
            std::vector<double> times = same ? present[0]->times : resample(present);
            Json keys = Json::list();
            Vec3 prev; bool hasPrev = false;
            for (double t : times) {
                Json k = Json::object();
                k.set("time", Json::of(std::round(t * 1e6) / 1e6));
                if (tr) { auto v = tr->sample(t); if (v.size() >= 3) k.set("position", jvec(Vec3(v[0], v[1], v[2]))); }
                if (er) { auto v = er->sample(t); if (v.size() >= 3) k.set("rotation", jvec(Vec3(v[0], v[1], v[2]))); }
                if (ro) {
                    auto v = ro->sample(t);
                    if (v.size() == 4) {
                        double q[4] = {v[0], v[1], v[2], v[3]};
                        Vec3 e = quatToEuler(q);
                        if (hasPrev) e = unwrap(e, prev);
                        prev = e; hasPrev = true;
                        k.set("rotation", jvec(e));
                    }
                }
                if (sc) { auto v = sc->sample(t); if (v.size() >= 3) k.set("scale", jvec(Vec3(v[0], v[1], v[2]))); }
                keys.push(std::move(k));
            }
            Json a = Json::object();
            a.set("interpolation", Json::of(same ? jsonInterp(present[0]->interp) : std::string("linear")));
            a.set("keyframes", std::move(keys));
            objs.at((size_t)oi).set("animation", std::move(a));
            ++applied;
        } else if (kind == "camera") {
            const Track* tr = find(tg, "translation");
            if (!tr) continue;
            const Track* tgt = find(tg, "target"); const Track* ro = find(tg, "rotation"); const Track* up = find(tg, "up");
            std::vector<const Track*> present;
            for (auto* t : {tr, tgt, ro, up}) if (t) present.push_back(t);
            bool same = sameTimes(present);
            std::vector<double> times = same ? tr->times : resample(present);
            Json& cam = root.at("camera");
            Vec3 p0, g0, u0; cameraAt(cam, 0, p0, g0, u0);
            double dist = std::max(0.1, (jv(cam["position"], p0) - jv(cam["target"], g0)).length());
            Json keys = Json::list();
            for (double t : times) {
                auto p = tr->sample(t);
                if (p.size() < 3) continue;
                Vec3 pos(p[0], p[1], p[2]), target = jv(cam["target"], g0);
                Json k = Json::object();
                k.set("time", Json::of(std::round(t * 1e6) / 1e6));
                if (tgt) { auto g = tgt->sample(t); if (g.size() >= 3) target = Vec3(g[0], g[1], g[2]); }
                else if (ro) {     // glTF のカメラ: 回転の前 (-Z) に dist 進んだ点を注視点に
                    auto q = ro->sample(t);
                    if (q.size() == 4) {
                        double qq[4] = {q[0], q[1], q[2], q[3]};
                        Mat4 R = trsMatrix(Vec3(), quatToEuler(qq), Vec3(1, 1, 1));
                        target = pos + R.dir(Vec3(0, 0, -1)).normalized() * dist;
                        Vec3 u = R.dir(Vec3(0, 1, 0));
                        if (!up && u.y < 0.999) k.set("up", jvec(u));
                    }
                }
                k.set("position", jvec(pos));
                k.set("target", jvec(target));
                if (up) { auto u = up->sample(t); if (u.size() >= 3) k.set("up", jvec(Vec3(u[0], u[1], u[2]))); }
                keys.push(std::move(k));
            }
            Json a = Json::object();
            a.set("interpolation", Json::of(same ? jsonInterp(tr->interp) : std::string("linear")));
            a.set("keyframes", std::move(keys));
            cam.set("animation", std::move(a));
            ++applied;
        } else if (kind == "light") {
            int idx = targetIndex[tg];
            const Track* tr = find(tg, "translation");
            Json& lights = root.at("lights");
            if (idx < 0 || idx >= (int)lights.size() || !tr) { missing.push_back(tg.second); continue; }
            Json keys = Json::list();
            for (size_t i = 0; i < tr->times.size(); ++i) {
                if (tr->values[i].size() < 3) continue;
                Json k = Json::object();
                k.set("time", Json::of(tr->times[i]));
                k.set("position", jvec(Vec3(tr->values[i][0], tr->values[i][1], tr->values[i][2])));
                keys.push(std::move(k));
            }
            Json a = Json::object();
            a.set("keyframes", std::move(keys));
            lights.at((size_t)idx).set("animation", std::move(a));
            ++applied;
        }
    }
    double last = 0;
    for (auto& t : tracks) last = std::max(last, t.times.back());
    double dur = std::max(clip.num("duration", 0), last);
    if (dur > 0) {
        Json& an = root.at("animation");
        if (!an.isObject()) an = Json::object();
        an.set("duration", Json::of(dur));
        an.set("fps", Json::of(fps));
    }
    if (summary) {
        *summary = std::to_string(applied) + " targets";
        if (!missing.empty()) {
            *summary += ", not found: ";
            for (size_t i = 0; i < missing.size() && i < 5; ++i) *summary += (i ? ", " : "") + missing[i];
        }
    }
    if (applied == 0) { if (error) *error = "no matching objects / camera in this scene"; return nullptr; }
    return rebuild(scene, root, error);
}

}  // namespace motion
}  // namespace rt
