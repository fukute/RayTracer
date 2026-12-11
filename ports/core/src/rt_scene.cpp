// =====================================================================
// rt_scene.cpp — JSON シーンの読み込みと、時刻ごとの「世界」の組み立て
// Loads the JSON scene (same format as the macOS app) and builds the world at a given time.
// =====================================================================
#include <cctype>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <functional>
#include <map>
#include <set>
#include <sstream>
#include "rt_gltf.h"
#include "rt_internal.h"

namespace rt {

static Vec3 v3(const Json& a, const Vec3& d) {
    if (!a.isArray() || a.size() < 3) return d;
    return Vec3(a[0].number(), a[1].number(), a[2].number());
}

// ---------------------------------------------------------------- キーフレームの補間 (Swift の Camera.interpolateVec と同じ)
struct Key { double t; Vec3 v; };

static Vec3 interpolate(const std::vector<Key>& k, double time, const std::string& mode) {
    if (k.empty()) return Vec3();
    if (k.size() == 1 || time <= k.front().t) return k.front().v;
    if (time >= k.back().t) return k.back().v;
    const bool linear = mode == "linear", curve = mode == "catmullrom";
    for (size_t i = 0; i + 1 < k.size(); ++i) {
        double t0 = k[i].t, t1 = k[i + 1].t;
        if (time >= t0 && time <= t1) {
            double a = (time - t0) / std::max(t1 - t0, 1e-12);
            if (curve) {     // Catmull-Rom: キーを必ず通って止まらない曲線
                auto at = [&](long j) { return k[(size_t)std::min<long>(std::max<long>(j, 0), (long)k.size() - 1)].v; };
                Vec3 p0 = at((long)i - 1), p1 = at((long)i), p2 = at((long)i + 1), p3 = at((long)i + 2);
                double u2 = a * a, u3 = u2 * a;
                return (p1 * 2 + (p2 - p0) * a + (p0 * 2 - p1 * 5 + p2 * 4 - p3) * u2 + (p1 * 3 - p0 - p2 * 3 + p3) * u3) * 0.5;
            }
            double s = linear ? a : a * a * (3 - 2 * a);    // 既定はなめらか (始めと終わりがゆっくり)
            return k[i].v + (k[i + 1].v - k[i].v) * s;
        }
    }
    return k.back().v;
}

static std::vector<Key> keys(const Json& frames, const char* field) {
    std::vector<Key> out;
    for (auto& f : frames.array())
        if (f[field].isArray()) out.push_back({f.num("time", 0), v3(f[field], Vec3())});
    return out;
}

// ---------------------------------------------------------------- Scene の中身
struct Scene::Impl {
    Json root;
    std::string basePath;
    RenderSettings settings;
    AnimationInfo anim;
    std::vector<std::string> warnings;
    std::map<std::string, std::unique_ptr<Material>> materials;
    Material fallback;                       // 材質が見つからないときの灰色
    std::vector<HittablePtr> shapes;         // 物体ごとの形 (物体自身の座標)。平面・非表示は nullptr
    std::vector<bool> isPlane;
    std::vector<std::shared_ptr<GltfInstance>> gltf;   // glTF / GLB の物体 (時刻ごとに形を作る)

    void warn(const std::string& m) { warnings.push_back(m); logMessage(m); }
    std::string resolve(const std::string& file) const {
        if (file.empty()) return file;
        if (file[0] == '/' || file[0] == ':' || file[0] == '\\' || (file.size() > 1 && file[1] == ':')) return file;   // 絶対パス (Windows の C: や Qt の :/ も)
        return basePath.empty() ? file : basePath + "/" + file;
    }
    const Material* material(const std::string& name) const {
        auto it = materials.find(name);
        return it != materials.end() ? it->second.get() : &fallback;
    }
    void buildMaterials();
    HittablePtr buildShape(const Json& o);
    std::shared_ptr<GltfInstance> pendingGltf;
    std::set<std::string> loggedFiles;   // buildShape が glTF を読んだときに入る
    void build(World& w, double time) const;
};

void Scene::Impl::buildMaterials() {
    fallback.kind = Material::Kind::Diffuse;
    fallback.albedo = makeSolid(Vec3(0.7, 0.7, 0.7));
    for (auto& kv : root["materials"].members()) {
        const Json& c = kv.second;
        auto m = std::make_unique<Material>();
        Vec3 albedo = v3(c["albedo"], Vec3(1, 1, 1));
        // 地の色の模様: 画像 → 格子線 → 市松 → 単色
        TexturePtr tex;
        if (c["texture"].isObject()) tex = makeImageTexture(resolve(c["texture"].str("file")), c["texture"]);
        const Json& cb = c["checkerboard"];
        if (!tex && cb.isObject()) {
            Vec3 a = v3(cb["colorA"], Vec3(1, 1, 1)), b = v3(cb["colorB"], Vec3(0, 0, 0));
            if (cb["gridColor"].isArray())
                tex = makeGrid(a, v3(cb["gridColor"], Vec3()), 1.0 / std::max(cb.num("scale", 1), 1e-6), cb.num("lineWidth", 0.04));
            else
                tex = makeChecker(a, b, cb.num("scale", 10));
        }
        if (!tex) tex = makeSolid(albedo);
        m->albedo = tex;
        std::string type = c.str("type", "diffuse");
        if (type == "metal" || type == "mirror") {
            m->kind = Material::Kind::Metal;
            m->fuzz = std::min(c.num("fuzz", 0), 1.0);
            m->reflectivity = c.num("reflectivity", 1);
        } else if (type == "glass" || type == "dielectric") {
            m->kind = Material::Kind::Glass;
            m->ior = c.num("ior", 1.5);
            m->glassColor = albedo;
        } else if (type == "emissive") {
            m->kind = Material::Kind::Emissive;
            m->emission = v3(c["emission"], Vec3()) * c.num("emissionStrength", 1);
        } else if (type == "phong") {
            m->kind = Material::Kind::Phong;
            m->specular = v3(c["specular"], Vec3(0.5, 0.5, 0.5));
            m->shininess = c.num("shininess", 32);
            m->phongReflect = c.num("reflectivity", 0);
        } else if (type == "pbr") {
            m->kind = Material::Kind::PBR;
            m->metallic = c.num("metallic", 0);
            TexturePtr rt;
            if (c["roughnessMap"].isObject()) rt = makeImageTexture(resolve(c["roughnessMap"].str("file")), c["roughnessMap"]);
            m->roughness = rt ? rt : makeSolid(Vec3(c.num("roughness", 0.5), 0, 0));
            if (c.num("emissionStrength", 0) > 0) m->emission = v3(c["emission"], Vec3()) * c.num("emissionStrength", 0);
        } else {
            m->kind = Material::Kind::Diffuse;
        }
        materials[kv.first] = std::move(m);
    }
}

HittablePtr Scene::Impl::buildShape(const Json& o) {
    const Material* m = material(o.str("material"));
    std::string t = o.str("type");
    if (t == "sphere") return makeSphere(o.num("radius", 1), m);
    if (t == "box") {
        Vec3 s = v3(o["size"], Vec3(2, 2, 2)) / 2;
        return makeBox(-s, s, m);
    }
    if (t == "cylinder") return makeCylinder(o.num("radius", 1), o.num("height", 2), m);
    if (t == "torus") return makeTorus(o.num("radius", 1), o.num("innerRadius", 0.3), m);
    if (t == "cone") return makeCone(o.num("radius", 1), o.num("height", 2), m);
    if (t == "sierpinski") return makeSierpinski(o.num("radius", 2), o.integer("levels", 3), m);
    if (t == "cubeframe") return makeCubeFrame(o["size"][0].number(2), o.num("innerRadius", 0.12), m);
    if (t == "holedcube") {
        double size = o["size"][0].number(2);
        return makeHoledCube(size, o.num("innerRadius", size * 0.42), m);
    }
    if (t == "gear") return makeGear(o.num("radius", 0.6), o.num("innerRadius", 0.25), o.integer("levels", 36), m);
    if (t == "sdf") {
        if (!o["sdf"].isObject()) { warn("⚠️ sdf: no expression (sdf)"); return nullptr; }
        Vec3 half = v3(o["bounds"], Vec3(2, 2, 2));
        return makeSDF(o["sdf"], half, o.num("stepScale", 0.7), m);
    }
    if (t == "voxel") {
        const Json& vc = o["voxels"];
        if (!vc.isObject()) { warn("⚠️ voxel: no voxels"); return nullptr; }
        std::vector<const Material*> pal; std::vector<std::string> chars;
        for (auto& kv : vc["palette"].members()) {
            auto it = materials.find(kv.second.string());
            if (it == materials.end()) continue;
            chars.push_back(kv.first); pal.push_back(it->second.get());
        }
        return makeVoxel(vc, pal, chars, m);
    }
    if (t == "mesh") {
        const Json& mc = o["mesh"];
        std::string file = mc.str("file");
        std::string lower = file; for (auto& ch : lower) ch = (char)std::tolower((unsigned char)ch);
        if (lower.size() > 4 && (lower.substr(lower.size() - 4) == ".glb" || lower.substr(lower.size() - 5) == ".gltf")) {
            std::string err;
            auto asset = loadGltfAsset(resolve(file), mc.integer("maxTextureSize", 2048), &err);
            if (!asset) { warn("⚠️ glTF: " + err); return nullptr; }
            GltfOptions go;
            go.fit = mc.num("fit", 0);
            go.anchorBottom = mc.str("anchor", "center") == "bottom";
            go.useFileMaterials = mc.flag("useFileMaterials", true);
            go.overrideMaterial = o.has("material") ? m : nullptr;
            const Json& hn = mc["hideNodes"];
            if (hn.isString()) go.hideNodes.push_back(hn.string());
            for (auto& h : hn.array()) go.hideNodes.push_back(h.string());
            go.playAnimation = mc.flag("playAnimation", true);
            go.animationIndex = mc.integer("animationIndex", 0);
            go.animationSpeed = mc.num("animationSpeed", 1);
            go.loop = mc.flag("loop", true);
            pendingGltf = std::make_shared<GltfInstance>(asset, go);
            if (loggedFiles.insert(file).second)      // 同じファイルを何度も置くとき (宇宙戦闘の戦闘機など) は 1 回だけ
                logMessage("🔷 glTF: " + file + "  triangles " + std::to_string(pendingGltf->triangleCount())
                           + (pendingGltf->clipDuration() > 0 ? "  animation " + std::to_string(pendingGltf->clipDuration()).substr(0, 5) + " s" : ""));
            return nullptr;
        }
        std::string err;
        auto mesh = loadMeshFile(resolve(file), mc.flag("smooth", true), mc.num("fit", 0), mc.str("anchor", "center") == "bottom", m, &err);
        if (!mesh) { warn("⚠️ " + err); return nullptr; }
        logMessage("🔷 Mesh: " + file + "  triangles " + std::to_string(mesh->triangleCount()));
        return mesh;
    }
    warn("⚠️ Unknown object type: " + t);
    return nullptr;
}

/// 時刻 time の物体の位置・回転・拡大
void objectTRS(const Json& o, double time, Vec3& p, Vec3& r, Vec3& s) {
    const Json& tr = o["transform"];
    p = v3(tr["position"], Vec3()); r = v3(tr["rotation"], Vec3()); s = v3(tr["scale"], Vec3(1, 1, 1));
    const Json& an = o["animation"];
    if (!an.isObject() || an["keyframes"].size() == 0) return;
    std::string mode = an.str("interpolation", "smooth");
    auto kp = keys(an["keyframes"], "position"), kr = keys(an["keyframes"], "rotation"), ks = keys(an["keyframes"], "scale");
    if (!kp.empty()) p = interpolate(kp, time, mode);
    if (!kr.empty()) r = interpolate(kr, time, mode);
    if (!ks.empty()) s = interpolate(ks, time, mode);
}

void Scene::Impl::build(World& w, double time) const {
    const Json& objs = root["objects"];
    std::vector<HittablePtr> bounded;
    for (size_t i = 0; i < objs.size(); ++i) {
        const Json& o = objs[i];
        if (!o.flag("visible", true)) continue;
        Vec3 p, r, s; objectTRS(o, time, p, r, s);
        if (isPlane[i]) {   // 無限平面は位置と法線だけを使う (Swift 版と同じ)
            w.unbounded.push_back(makePlane(p, v3(o["normal"], Vec3(0, 1, 0)), material(o.str("material"))));
            continue;
        }
        if (gltf[i]) {
            Mat4 M = trsMatrix(p, r, s);
            HittablePtr g = gltf[i]->geometry(time);
            bool identity = p.length2() == 0 && r.length2() == 0 && s.x == 1 && s.y == 1 && s.z == 1;
            bounded.push_back(identity ? g : makeTransformed(g, M));
            if (o["mesh"].flag("useFileLights", false)) gltf[i]->lights(time, M, w.lights);
            continue;
        }
        if (!shapes[i]) continue;
        bool identity = p.length2() == 0 && r.length2() == 0 && s.x == 1 && s.y == 1 && s.z == 1;
        bounded.push_back(identity ? shapes[i] : makeTransformed(shapes[i], trsMatrix(p, r, s)));
    }
    w.bvh = std::make_shared<BVH>(bounded);

    // 光源
    bool fileLights = false;
    for (size_t i = 0; i < gltf.size(); ++i)
        if (gltf[i] && objs[i].flag("visible", true) && objs[i]["mesh"].flag("useFileLights", false) && gltf[i]->hasLights()) fileLights = true;
    for (auto& l : root["lights"].array()) {
        if (fileLights && l.flag("autoLight", false)) continue;   // ファイルに光源があれば仮の太陽は消す
        Light L;
        std::string t = l.str("type", "point");
        L.color = v3(l["color"], Vec3(1, 1, 1));
        L.intensity = l.num("intensity", 1);
        L.castShadows = l.flag("castShadows", true);
        L.radius = l.num("radius", 0);
        Vec3 pos = v3(l["position"], Vec3());
        auto kp = keys(l["animation"]["keyframes"], "position");
        if (!kp.empty()) pos = interpolate(kp, time, "smooth");
        L.pos = pos;
        if (t == "ambient") L.kind = Light::Kind::Ambient;
        else if (t == "point") L.kind = Light::Kind::Point;
        else if (t == "directional" || t == "sun") { L.kind = Light::Kind::Directional; L.dir = -v3(l["direction"], Vec3(0, -1, 0)); }
        else if (t == "area") { L.kind = Light::Kind::Area; L.radius = l.num("radius", 1); }
        else if (t == "spot") {
            L.kind = Light::Kind::Spot; L.dir = v3(l["direction"], Vec3(0, -1, 0));
            L.spotAngle = l.num("spotAngle", 30); L.spotFalloff = l.num("spotFalloff", 10);
        } else continue;
        w.lights.push_back(L);
    }

    // 空
    const Json& sb = root["skybox"];
    if (sb.isObject()) {
        w.sky.type = sb.str("type", "gradient");
        w.sky.top = v3(sb["topColor"], Vec3(0.5, 0.7, 1.0));
        w.sky.bottom = v3(sb["bottomColor"], Vec3(1, 1, 1));
        w.sky.intensity = sb.num("intensity", 1);
        w.sky.lightScale = sb.num("lightScale", 1);
        w.sky.fogDensity = sb.num("fogDensity", 0);
    }
    w.maxDepth = settings.maxDepth;
}

/// カメラ (時刻 time の位置・注視点・上)
const Json& sceneRoot(const Scene& s) { return s.impl->root; }
const std::string& sceneBasePath(const Scene& s) { return s.impl->basePath; }

void cameraAt(const Json& c, double time, Vec3& pos, Vec3& target, Vec3& up) {
    pos = v3(c["position"], Vec3(0, 1, 5)); target = v3(c["target"], Vec3()); up = v3(c["up"], Vec3(0, 1, 0));
    const Json& an = c["animation"];
    if (!an.isObject() || an["keyframes"].size() == 0) return;
    std::string mode = an.str("interpolation", "smooth");
    pos = interpolate(keys(an["keyframes"], "position"), time, mode);
    target = interpolate(keys(an["keyframes"], "target"), time, mode);
    bool anyUp = false;
    std::vector<Key> ku;
    for (auto& f : an["keyframes"].array()) {
        anyUp |= f["up"].isArray();
        ku.push_back({f.num("time", 0), v3(f["up"], up)});
    }
    if (anyUp) {
        Vec3 u = interpolate(ku, time, mode);
        if (u.length2() > 1e-12) up = u.normalized();
    }
}

// ---------------------------------------------------------------- 公開 API
std::shared_ptr<Scene> Scene::loadText(const std::string& text, const std::string& basePath, std::string* error) {
    std::string perr;
    Json root = Json::parse(text, &perr);
    if (!root.isObject()) { if (error) *error = "JSON: " + (perr.empty() ? std::string("not an object") : perr); return nullptr; }
    auto s = std::make_shared<Scene>();
    s->impl = std::make_shared<Impl>();
    Impl& im = *s->impl;
    im.root = std::move(root);
    im.basePath = basePath;
    const Json& st = im.root["settings"];
    im.settings.width = std::max(1, st.integer("width", 800));
    im.settings.height = std::max(1, st.integer("height", 600));
    im.settings.samplesPerPixel = std::max(1, st.integer("samplesPerPixel", 64));
    im.settings.maxDepth = std::max(1, st.integer("maxDepth", 50));
    im.settings.gamma = st.num("gamma", 2.2);
    im.settings.toneMapping = st.str("toneMapping", "aces");
    const Json& an = im.root["animation"];
    if (an.isObject()) { im.anim.duration = an.num("duration", 0); im.anim.fps = an.num("fps", 24); }
    im.buildMaterials();
    const Json& objs = im.root["objects"];
    im.shapes.resize(objs.size());
    im.isPlane.resize(objs.size());
    im.gltf.resize(objs.size());
    for (size_t i = 0; i < objs.size(); ++i) {
        im.isPlane[i] = objs[i].str("type") == "plane";
        if (im.isPlane[i]) continue;
        im.shapes[i] = im.buildShape(objs[i]);
        im.gltf[i] = std::move(im.pendingGltf);
        im.pendingGltf.reset();
        // シーンにアニメーションの指定が無ければ、glTF の動きの長さをそのまま使う
        if (im.gltf[i] && im.anim.duration <= 0 && im.gltf[i]->clipDuration() > 0) im.anim.duration = im.gltf[i]->clipDuration();
    }
    return s;
}

bool Scene::isModelFile(const std::string& path) {
    std::string l = path;
    for (auto& c : l) c = (char)std::tolower((unsigned char)c);
    auto ends = [&](const char* e) { size_t n = std::strlen(e); return l.size() >= n && l.compare(l.size() - n, n, e) == 0; };
    return ends(".gltf") || ends(".glb") || ends(".obj") || ends(".stl");
}

static std::string jsonEscape(const std::string& s) {
    std::string o;
    for (char c : s) {
        if (c == '"' || c == '\\') { o.push_back('\\'); o.push_back(c); }
        else if ((unsigned char)c < 0x20) { char b[8]; std::snprintf(b, sizeof b, "\\u%04x", c); o += b; }
        else o.push_back(c);
    }
    return o;
}

/// 3D モデルを、床・太陽・空・カメラの一周付きのお試しシーンに置く (macOS 版 ModelScene.swift と同じ考え方)
static std::shared_ptr<Scene> loadModelScene(const std::string& path, std::string* error) {
    std::string l = path;
    for (auto& c : l) c = (char)std::tolower((unsigned char)c);
    bool gltf = l.size() > 4 && (l.compare(l.size() - 4, 4, ".glb") == 0 || l.compare(l.size() - 5, 5, ".gltf") == 0);
    const double fit = 4;
    AABB b; double clip = 0; bool fileLights = false, hideBg = false;
    if (gltf) {
        auto asset = loadGltfAsset(path, 2048, error);
        if (!asset) return nullptr;
        GltfOptions go; go.fit = fit; go.anchorBottom = true;
        // Sketchfab のモデルに付いてくる大きな背景板 ("bg") は隠す
        hideBg = GltfInstance(asset, go).hasNodeNamed("bg");
        if (hideBg) go.hideNodes.push_back("bg");
        GltfInstance inst(asset, go);
        b = inst.bounds(); clip = inst.clipDuration(); fileLights = inst.hasLights();
    } else {
        Material dummy;
        auto mesh = loadMeshFile(path, true, fit, true, &dummy, error);
        if (!mesh) return nullptr;
        mesh->bounds(b);
    }
    double h = std::max(b.hi.y - b.lo.y, 0.5);
    double radius = std::max(5.5, (b.hi - b.lo).length() * 1.25);
    double duration = clip > 0 ? std::max(clip, 2.0) : 6.0;
    Vec3 target(0, h * 0.45, 0);
    double camY = h * 0.55 + radius * 0.22;
    std::string keys;
    const int n = 12;
    for (int i = 0; i <= n; ++i) {      // 一周 (曲線で止まらずに回る)
        double a = 2 * kPi * i / n, t = duration * i / n;
        char buf[256];
        std::snprintf(buf, sizeof buf, "%s{\"time\":%.4f,\"position\":[%.4f,%.4f,%.4f],\"target\":[%.4f,%.4f,%.4f]}",
                      i ? "," : "", t, std::sin(a) * radius, camY, std::cos(a) * radius, target.x, target.y, target.z);
        keys += buf;
    }
    char head[2048];
    std::snprintf(head, sizeof head,
        "{\"settings\":{\"width\":1280,\"height\":720,\"samplesPerPixel\":64,\"maxDepth\":8,\"gamma\":2.2,\"toneMapping\":\"aces\"},"
        "\"camera\":{\"position\":[0,%.4f,%.4f],\"target\":[%.4f,%.4f,%.4f],\"fov\":40,"
        "\"animation\":{\"interpolation\":\"catmullrom\",\"keyframes\":[",
        camY, radius, target.x, target.y, target.z);
    std::string js = head + keys + "]}},";
    js += "\"skybox\":{\"type\":\"gradient\",\"topColor\":[0.22,0.34,0.55],\"bottomColor\":[0.62,0.66,0.72],\"intensity\":1,\"lightScale\":0.8,\"fogDensity\":0.012},";
    js += "\"lights\":[{\"type\":\"ambient\",\"color\":[1,1,1],\"intensity\":0.08},"
          "{\"type\":\"directional\",\"autoLight\":true,\"direction\":[-0.45,-1,-0.35],\"color\":[1,0.97,0.92],\"intensity\":1.5,\"radius\":0.03}],";
    js += "\"materials\":{\"floor\":{\"type\":\"phong\",\"checkerboard\":{\"colorA\":[0.32,0.32,0.33],\"colorB\":[0.32,0.32,0.33],"
          "\"gridColor\":[0.2,0.2,0.22],\"scale\":1,\"lineWidth\":0.02},\"shininess\":16,\"reflectivity\":0.06},"
          "\"model\":{\"type\":\"pbr\",\"albedo\":[0.7,0.7,0.72],\"roughness\":0.45,\"metallic\":0}},";
    js += "\"objects\":[{\"name\":\"Floor\",\"type\":\"plane\",\"material\":\"floor\",\"normal\":[0,1,0],\"transform\":{\"position\":[0,0,0]}},";
    js += std::string("{\"name\":\"Model\",\"type\":\"mesh\",") + (gltf ? "" : "\"material\":\"model\",")
          + "\"mesh\":{\"file\":\"" + jsonEscape(path) + "\",\"fit\":4,\"anchor\":\"bottom\",\"smooth\":true"
          + (gltf ? ",\"useFileLights\":true,\"playAnimation\":true" : "") + (hideBg ? ",\"hideNodes\":[\"bg\"]" : "") + "}}],";
    char tail[128];
    std::snprintf(tail, sizeof tail, "\"animation\":{\"duration\":%.4f,\"fps\":24}}", duration);
    js += tail;
    std::string base = path;
    size_t slash = base.find_last_of("/\\");
    base = slash == std::string::npos ? std::string(".") : base.substr(0, slash);
    auto scene = Scene::loadText(js, base, error);
    if (scene && fileLights) logMessage("💡 glTF lights are used (the default sun is off)");
    return scene;
}

std::shared_ptr<Scene> Scene::loadFile(const std::string& path, std::string* error) {
    if (isModelFile(path)) return loadModelScene(path, error);
    std::string text;
    if (!readFileBytes(path, text)) { if (error) *error = "cannot open " + path; return nullptr; }
    std::string base = path;
    size_t slash = base.find_last_of("/\\");
    base = slash == std::string::npos ? std::string(".") : base.substr(0, slash);
    return loadText(text, base, error);
}

const RenderSettings& Scene::settings() const { return impl->settings; }
AnimationInfo Scene::animation() const { return impl->anim; }
std::size_t Scene::objectCount() const { return impl->root["objects"].size(); }
std::size_t Scene::lightCount() const { return impl->root["lights"].size(); }
std::size_t Scene::materialCount() const { return impl->materials.size(); }
const std::vector<std::string>& Scene::warnings() const { return impl->warnings; }

// rt_render.cpp から使う
void buildWorld(const Scene& s, double time, World& w, double aspect) {
    s.impl->build(w, time);
    Vec3 pos, target, up;
    cameraAt(s.impl->root["camera"], time, pos, target, up);
    const Json& c = s.impl->root["camera"];
    double fov = c.num("fov", 45);
    // useFileCamera: glTF 内のカメラ (動きを含む) から見る
    const Scene::Impl& im = *s.impl;
    const Json& objs = im.root["objects"];
    for (size_t i = 0; i < im.gltf.size(); ++i) {
        if (!im.gltf[i] || !objs[i]["mesh"].flag("useFileCamera", false) || !im.gltf[i]->hasCamera()) continue;
        Vec3 p, r, sc; objectTRS(objs[i], time, p, r, sc);
        if (im.gltf[i]->camera(time, trsMatrix(p, r, sc), pos, target, up, fov)) break;
    }
    double focus = c.num("focusDistance", (pos - target).length());
    w.camera.setup(pos, target, up, fov, c.num("aperture", 0), focus, aspect);
}

}  // namespace rt
