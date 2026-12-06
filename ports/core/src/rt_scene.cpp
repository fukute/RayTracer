// =====================================================================
// rt_scene.cpp — JSON シーンの読み込みと、時刻ごとの「世界」の組み立て
// Loads the JSON scene (same format as the macOS app) and builds the world at a given time.
// =====================================================================
#include <cctype>
#include <fstream>
#include <functional>
#include <map>
#include <sstream>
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
            warn("⚠️ glTF / GLB is not supported yet in this version (planned): " + file);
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
static void objectTRS(const Json& o, double time, Vec3& p, Vec3& r, Vec3& s) {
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
        if (!shapes[i]) continue;
        bool identity = p.length2() == 0 && r.length2() == 0 && s.x == 1 && s.y == 1 && s.z == 1;
        bounded.push_back(identity ? shapes[i] : makeTransformed(shapes[i], trsMatrix(p, r, s)));
    }
    w.bvh = std::make_shared<BVH>(bounded);

    // 光源
    for (auto& l : root["lights"].array()) {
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
static void cameraAt(const Json& c, double time, Vec3& pos, Vec3& target, Vec3& up) {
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
    for (size_t i = 0; i < objs.size(); ++i) {
        im.isPlane[i] = objs[i].str("type") == "plane";
        if (!im.isPlane[i]) im.shapes[i] = im.buildShape(objs[i]);
    }
    return s;
}

std::shared_ptr<Scene> Scene::loadFile(const std::string& path, std::string* error) {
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
    double focus = c.num("focusDistance", (pos - target).length());
    w.camera.setup(pos, target, up, c.num("fov", 45), c.num("aperture", 0), focus, aspect);
}

}  // namespace rt
