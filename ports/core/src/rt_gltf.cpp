// =====================================================================
// rt_gltf.cpp — glTF 2.0 / GLB の読み込み (macOS 版 GLTFLoader.swift の C++ 移植)
// glTF 2.0 / GLB loader (port of GLTFLoader.swift).
//
//  対応: .gltf (+ .bin / 画像ファイル / data: URI)、.glb、ノード階層 (行列 / 移動・回転・拡大)、
//        三角形・ストリップ・ファン、各種数値型 (正規化整数・sparse を含む)、
//        PBR 材質 (baseColor・metallic/roughness・法線マップ・発光・MASK / BLEND)、
//        KHR_materials_transmission / ior / clearcoat / emissive_strength / unlit、
//        KHR_texture_transform、EXT_texture_webp、KHR_lights_punctual、カメラ、
//        アニメーション (移動・回転・拡大、LINEAR / STEP / CUBICSPLINE)
//  未対応: スキン (骨) とモーフは基本の姿勢で描く、Draco / meshopt 圧縮
// =====================================================================
#include "rt_gltf.h"
#include <algorithm>
#include <atomic>
#include <cctype>
#include <functional>
#include <cmath>
#include <cstring>
#include <map>
#include <thread>

namespace rt {

// ---------------------------------------------------------------- 小道具
static bool endsWithCI(const std::string& s, const std::string& suf) {
    if (s.size() < suf.size()) return false;
    for (size_t i = 0; i < suf.size(); ++i)
        if (std::tolower((unsigned char)s[s.size() - suf.size() + i]) != std::tolower((unsigned char)suf[i])) return false;
    return true;
}

static std::string base64Decode(const std::string& in, size_t start) {
    static int T[256];
    static bool init = [] {
        for (int& v : T) v = -1;
        const char* a = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        for (int i = 0; i < 64; ++i) T[(unsigned char)a[i]] = i;
        T[(unsigned char)'-'] = 62; T[(unsigned char)'_'] = 63;
        return true;
    }();
    (void)init;
    std::string out;
    out.reserve((in.size() - start) * 3 / 4);
    int val = 0, bits = -8;
    for (size_t i = start; i < in.size(); ++i) {
        int c = T[(unsigned char)in[i]];
        if (c < 0) continue;
        val = (val << 6) | c; bits += 6;
        if (bits >= 0) { out.push_back((char)((val >> bits) & 0xFF)); bits -= 8; }
    }
    return out;
}

static std::string percentDecode(const std::string& s) {
    std::string o;
    for (size_t i = 0; i < s.size(); ++i) {
        if (s[i] == '%' && i + 2 < s.size() && std::isxdigit((unsigned char)s[i + 1]) && std::isxdigit((unsigned char)s[i + 2])) {
            o.push_back((char)std::stoi(s.substr(i + 1, 2), nullptr, 16)); i += 2;
        } else o.push_back(s[i]);
    }
    return o;
}

static Mat4 quatMatrix(const double q[4]) {
    double x = q[0], y = q[1], z = q[2], w = q[3];
    double n = std::sqrt(x * x + y * y + z * z + w * w);
    if (n > 1e-12) { x /= n; y /= n; z /= n; w /= n; }
    Mat4 r;
    r.m[0][0] = 1 - 2 * (y * y + z * z); r.m[0][1] = 2 * (x * y - z * w);     r.m[0][2] = 2 * (x * z + y * w);
    r.m[1][0] = 2 * (x * y + z * w);     r.m[1][1] = 1 - 2 * (x * x + z * z); r.m[1][2] = 2 * (y * z - x * w);
    r.m[2][0] = 2 * (x * z - y * w);     r.m[2][1] = 2 * (y * z + x * w);     r.m[2][2] = 1 - 2 * (x * x + y * y);
    return r;
}

// ---------------------------------------------------------------- 読み込んだ中身
struct GPrim {
    std::vector<float> pos, nrm, uv;     // 3, 3, 2 個ずつ
    std::vector<uint32_t> idx;
    int material = -1;
};
struct GNode {
    std::string name;
    int mesh = -1, camera = -1, light = -1;
    std::vector<int> children;
    bool hasMatrix = false;
    Mat4 matrix;
    Vec3 t, s{1, 1, 1};
    double q[4] = {0, 0, 0, 1};
};
struct GSampler { std::vector<float> in, out; int interp = 0; };   // 0 LINEAR, 1 STEP, 2 CUBICSPLINE
struct GChannel { int node = -1, path = 0, sampler = -1; };         // path: 0 移動, 1 回転, 2 拡大
struct GClip { std::string name; std::vector<GSampler> samplers; std::vector<GChannel> channels; double duration = 0; };
struct GLight { int type = 0; Vec3 color{1, 1, 1}; double intensity = 1, inner = 0, outer = kPi / 4; };   // 0 dir, 1 point, 2 spot
struct GCamera { double yfov = 0.8; };

class GltfAsset {
public:
    std::string path;
    std::vector<std::vector<GPrim>> meshes;
    std::vector<GNode> nodes;
    std::vector<int> roots;
    std::vector<GClip> clips;
    std::vector<GLight> lights;
    std::vector<GCamera> cameras;
    std::vector<std::unique_ptr<Material>> materials;
    Material defaultMaterial;

    /// 各ノードの世界の行列 (clip / t があればその時刻の姿勢)
    void worldMatrices(const GClip* clip, double t, std::vector<Mat4>& W, std::vector<char>& reach) const;
};

// ---------------------------------------------------------------- 読み込み
namespace {
struct Loader {
    Json doc;
    std::string dir;
    std::vector<std::string> buffers;
    std::string* error = nullptr;
    int maxTex = 2048;

    bool fail(const std::string& m) { if (error) *error = m; return false; }

    std::string resolve(const std::string& uri) const {
        std::string u = percentDecode(uri);
        if (!u.empty() && (u[0] == '/' || u[0] == '\\' || (u.size() > 1 && u[1] == ':'))) return u;
        return dir.empty() ? u : dir + "/" + u;
    }

    bool loadUri(const std::string& uri, std::string& data) const {
        if (uri.compare(0, 5, "data:") == 0) {
            size_t comma = uri.find(',');
            if (comma == std::string::npos) return false;
            if (uri.substr(0, comma).find(";base64") == std::string::npos) { data = percentDecode(uri.substr(comma + 1)); return true; }
            data = base64Decode(uri, comma + 1);
            return true;
        }
        return readFileBytes(resolve(uri), data);
    }

    /// bufferView の中身 (先頭のポインタと長さ)
    bool view(int vi, const unsigned char*& p, size_t& len, size_t& stride) const {
        const Json& bv = doc["bufferViews"][(size_t)vi];
        int b = bv.integer("buffer", -1);
        if (b < 0 || b >= (int)buffers.size()) return false;
        size_t off = (size_t)bv.num("byteOffset", 0);
        len = (size_t)bv.num("byteLength", 0);
        stride = (size_t)bv.num("byteStride", 0);
        if (off + len > buffers[b].size()) return false;
        p = (const unsigned char*)buffers[b].data() + off;
        return true;
    }

    static int compCount(const std::string& type) {
        if (type == "SCALAR") return 1;
        if (type == "VEC2") return 2;
        if (type == "VEC3") return 3;
        if (type == "VEC4") return 4;
        if (type == "MAT2") return 4;
        if (type == "MAT3") return 9;
        if (type == "MAT4") return 16;
        return 0;
    }
    static int compSize(int ct) {
        switch (ct) { case 5120: case 5121: return 1; case 5122: case 5123: return 2; case 5125: case 5126: return 4; }
        return 0;
    }
    static double readComp(const unsigned char* p, int ct, bool normalized) {
        switch (ct) {
        case 5126: { float f; std::memcpy(&f, p, 4); return f; }
        case 5120: { int8_t v = (int8_t)p[0]; return normalized ? std::max(v / 127.0, -1.0) : v; }
        case 5121: { uint8_t v = p[0]; return normalized ? v / 255.0 : v; }
        case 5122: { int16_t v; std::memcpy(&v, p, 2); return normalized ? std::max(v / 32767.0, -1.0) : v; }
        case 5123: { uint16_t v; std::memcpy(&v, p, 2); return normalized ? v / 65535.0 : v; }
        case 5125: { uint32_t v; std::memcpy(&v, p, 4); return normalized ? v / 4294967295.0 : v; }
        }
        return 0;
    }

    /// accessor を float の並びに (sparse にも対応)
    bool accessor(int ai, std::vector<float>& out, int& comps) const {
        const Json& a = doc["accessors"][(size_t)ai];
        if (!a.isObject()) return false;
        comps = compCount(a.str("type"));
        int ct = a.integer("componentType", 5126);
        int cs = compSize(ct);
        size_t count = (size_t)a.num("count", 0);
        bool norm = a.flag("normalized", false);
        if (!comps || !cs) return false;
        out.assign(count * comps, 0.f);
        if (a.has("bufferView")) {
            const unsigned char* p; size_t len, stride;
            if (!view(a.integer("bufferView", 0), p, len, stride)) return false;
            size_t off = (size_t)a.num("byteOffset", 0);
            size_t elem = (size_t)comps * cs;
            if (stride == 0) stride = elem;
            if (count && off + (count - 1) * stride + elem > len) return false;
            for (size_t i = 0; i < count; ++i)
                for (int c = 0; c < comps; ++c) out[i * comps + c] = (float)readComp(p + off + i * stride + (size_t)c * cs, ct, norm);
        }
        const Json& sp = a["sparse"];
        if (sp.isObject()) {
            size_t n = (size_t)sp.num("count", 0);
            const Json& si = sp["indices"]; const Json& sv = sp["values"];
            const unsigned char *pi, *pv; size_t li, lv, s1, s2;
            if (!view(si.integer("bufferView", 0), pi, li, s1) || !view(sv.integer("bufferView", 0), pv, lv, s2)) return false;
            pi += (size_t)si.num("byteOffset", 0); pv += (size_t)sv.num("byteOffset", 0);
            int ict = si.integer("componentType", 5125), ics = compSize(ict);
            for (size_t k = 0; k < n; ++k) {
                size_t target = (size_t)readComp(pi + k * ics, ict, false);
                if (target >= count) continue;
                for (int c = 0; c < comps; ++c) out[target * comps + c] = (float)readComp(pv + (k * comps + c) * cs, ct, norm);
            }
        }
        return true;
    }

    // ------------------------------------------------ テクスチャ
    std::vector<std::shared_ptr<RGBAImage>> images;
    std::vector<char> imageUsed;

    void markTexture(const Json& info) {
        if (!info.isObject()) return;
        int src = textureSource(info.integer("index", -1));
        if (src >= 0 && src < (int)imageUsed.size()) imageUsed[src] = 1;
    }
    int textureSource(int ti) const {
        const Json& t = doc["textures"][(size_t)ti];
        if (!t.isObject()) return -1;
        const Json& ext = t["extensions"];
        if (ext["EXT_texture_webp"].isObject()) return ext["EXT_texture_webp"].integer("source", -1);
        if (t.has("source")) return t.integer("source", -1);
        if (ext["KHR_texture_basisu"].isObject()) return -1;
        return -1;
    }

    static void downscale(RGBAImage& im, int maxSize) {
        if (maxSize <= 0 || std::max(im.w, im.h) <= maxSize) return;
        double f = (double)maxSize / std::max(im.w, im.h);
        int nw = std::max(1, (int)(im.w * f)), nh = std::max(1, (int)(im.h * f));
        std::vector<unsigned char> px((size_t)nw * nh * 4);
        for (int y = 0; y < nh; ++y) {
            int y0 = y * im.h / nh, y1 = std::max(y0 + 1, (y + 1) * im.h / nh);
            for (int x = 0; x < nw; ++x) {
                int x0 = x * im.w / nw, x1 = std::max(x0 + 1, (x + 1) * im.w / nw);
                unsigned sum[4] = {0, 0, 0, 0}, n = 0;
                for (int yy = y0; yy < y1; ++yy)
                    for (int xx = x0; xx < x1; ++xx, ++n)
                        for (int k = 0; k < 4; ++k) sum[k] += im.px[((size_t)yy * im.w + xx) * 4 + k];
                for (int k = 0; k < 4; ++k) px[((size_t)y * nw + x) * 4 + k] = (unsigned char)(sum[k] / n);
            }
        }
        im.w = nw; im.h = nh; im.px.swap(px);
    }

    void decodeImages() {
        const Json& imgs = doc["images"];
        images.assign(imgs.size(), nullptr);
        std::vector<size_t> todo;
        for (size_t i = 0; i < imgs.size(); ++i) if (imageUsed[i]) todo.push_back(i);
        std::vector<std::string> warn(imgs.size());
        auto work = [&](size_t i) {
            const Json& im = imgs[i];
            std::string bytes;
            if (im.has("bufferView")) {
                const unsigned char* p; size_t len, stride;
                if (view(im.integer("bufferView", 0), p, len, stride)) bytes.assign((const char*)p, len);
            } else if (im.has("uri")) {
                loadUri(im.str("uri"), bytes);
            }
            auto out = std::make_shared<RGBAImage>();
            if (bytes.empty() || !decodeImage(bytes, *out)) {
                warn[i] = "⚠️ glTF: cannot decode image " + std::to_string(i) + " " + im.str("uri", im.str("mimeType"));
                return;
            }
            downscale(*out, maxTex);
            images[i] = out;
        };
        // 画像の展開は重いので全コアで並列に
        unsigned nt = std::max(1u, std::min<unsigned>(std::thread::hardware_concurrency(), (unsigned)todo.size()));
        std::atomic<size_t> next{0};
        std::vector<std::thread> th;
        for (unsigned k = 0; k < nt; ++k)
            th.emplace_back([&] { for (size_t j; (j = next++) < todo.size();) work(todo[j]); });
        for (auto& t : th) t.join();
        for (auto& w : warn) if (!w.empty()) logMessage(w);
    }

    TexRef texRef(const Json& info) const {
        TexRef r;
        if (!info.isObject()) return r;
        int ti = info.integer("index", -1);
        int src = textureSource(ti);
        if (src < 0 || src >= (int)images.size() || !images[src]) return r;
        r.img = images[src];
        const Json& t = doc["textures"][(size_t)ti];
        if (t.has("sampler")) {
            const Json& s = doc["samplers"][(size_t)t.integer("sampler", 0)];
            auto wrap = [](int w) { return w == 33071 ? 1 : (w == 33648 ? 2 : 0); };
            r.wrapS = wrap(s.integer("wrapS", 10497)); r.wrapT = wrap(s.integer("wrapT", 10497));
            r.nearest = s.integer("magFilter", 9729) == 9728;
        }
        const Json& tt = info["extensions"]["KHR_texture_transform"];
        if (tt.isObject()) {
            double ox = tt["offset"][0].number(0), oy = tt["offset"][1].number(0);
            double sx = tt["scale"][0].number(1), sy = tt["scale"][1].number(1);
            double rot = tt.num("rotation", 0), c = std::cos(rot), s = std::sin(rot);
            // uv' = T · R · S · uv  (R は v が下向きの UV で反時計回り)
            r.m[0] = c * sx; r.m[1] = s * sy; r.m[2] = ox;
            r.m[3] = -s * sx; r.m[4] = c * sy; r.m[5] = oy;
        }
        return r;
    }

    // ------------------------------------------------ 材質
    void buildMaterials(GltfAsset& a) {
        const Json& mats = doc["materials"];
        imageUsed.assign(doc["images"].size(), 0);
        for (auto& m : mats.array()) {
            const Json& pbr = m["pbrMetallicRoughness"];
            const Json& ext = m["extensions"];
            markTexture(pbr["baseColorTexture"]); markTexture(pbr["metallicRoughnessTexture"]);
            markTexture(m["normalTexture"]); markTexture(m["emissiveTexture"]);
            markTexture(ext["KHR_materials_transmission"]["transmissionTexture"]);
        }
        decodeImages();
        for (auto& m : mats.array()) {
            auto g = std::make_shared<GltfMat>();
            const Json& pbr = m["pbrMetallicRoughness"];
            const Json& bc = pbr["baseColorFactor"];
            if (bc.isArray()) { g->baseColor = Vec3(bc[0].number(1), bc[1].number(1), bc[2].number(1)); g->baseAlpha = bc[3].number(1); }
            g->baseTex = texRef(pbr["baseColorTexture"]);
            g->metallic = pbr.num("metallicFactor", 1);
            g->roughness = pbr.num("roughnessFactor", 1);
            g->mrTex = texRef(pbr["metallicRoughnessTexture"]);
            g->normalTex = texRef(m["normalTexture"]);
            g->normalScale = m["normalTexture"].num("scale", 1);
            g->emissiveTex = texRef(m["emissiveTexture"]);
            const Json& ef = m["emissiveFactor"];
            const Json& ext = m["extensions"];
            double strength = ext["KHR_materials_emissive_strength"].num("emissiveStrength", 1);
            if (ef.isArray()) g->emissive = Vec3(ef[0].number(0), ef[1].number(0), ef[2].number(0)) * strength;
            std::string am = m.str("alphaMode", "OPAQUE");
            g->alphaMode = am == "MASK" ? 1 : (am == "BLEND" ? 2 : 0);
            g->cutoff = m.num("alphaCutoff", 0.5);
            const Json& tr = ext["KHR_materials_transmission"];
            if (tr.isObject()) {
                g->transmission = tr.num("transmissionFactor", 0); g->transmissionTex = texRef(tr["transmissionTexture"]);
                // 金属度を書かずに透過だけ指定したガラス (既定の金属度 1 のまま) は、ガラスとして扱う
                if (g->transmission > 0 && !pbr.has("metallicFactor") && !g->mrTex) g->metallic = 0;
            }
            g->ior = ext["KHR_materials_ior"].num("ior", 1.5);
            const Json& cc = ext["KHR_materials_clearcoat"];
            if (cc.isObject()) { g->clearcoat = cc.num("clearcoatFactor", 0); g->clearcoatRoughness = cc.num("clearcoatRoughnessFactor", 0); }
            g->unlit = ext["KHR_materials_unlit"].isObject();
            // 透過 (transmission) のあるガラスは、半透明 (BLEND) で素通りさせず屈折で描く (色の付き方は不透明度で弱める)
            if (g->alphaMode == 2 && g->transmission > 0) { g->alphaMode = 0; g->tintByAlpha = true; }
            auto mat = std::make_unique<Material>();
            mat->kind = Material::Kind::GLTF;
            mat->gltf = g;
            a.materials.push_back(std::move(mat));
        }
        auto g = std::make_shared<GltfMat>();
        g->metallic = 0; g->roughness = 0.6; g->baseColor = Vec3(0.8, 0.8, 0.8);
        a.defaultMaterial.kind = Material::Kind::GLTF;
        a.defaultMaterial.gltf = g;
    }

    // ------------------------------------------------ 形
    bool buildMeshes(GltfAsset& a) {
        size_t skippedModes = 0;
        for (auto& mesh : doc["meshes"].array()) {
            std::vector<GPrim> prims;
            for (auto& p : mesh["primitives"].array()) {
                int mode = p.integer("mode", 4);
                if (mode != 4 && mode != 5 && mode != 6) { ++skippedModes; continue; }
                if (p["extensions"]["KHR_draco_mesh_compression"].isObject() && !p["attributes"].has("POSITION")) continue;
                GPrim g;
                int comps = 0;
                const Json& at = p["attributes"];
                if (!at.has("POSITION") || !accessor(at.integer("POSITION", 0), g.pos, comps) || comps != 3) continue;
                if (at.has("NORMAL")) { std::vector<float> n; if (accessor(at.integer("NORMAL", 0), n, comps) && comps == 3 && n.size() == g.pos.size()) g.nrm.swap(n); }
                if (at.has("TEXCOORD_0")) { std::vector<float> t; if (accessor(at.integer("TEXCOORD_0", 0), t, comps) && comps == 2 && t.size() / 2 == g.pos.size() / 3) g.uv.swap(t); }
                size_t nv = g.pos.size() / 3;
                std::vector<uint32_t> raw;
                if (p.has("indices")) {
                    std::vector<float> f;
                    if (!accessor(p.integer("indices", 0), f, comps)) continue;
                    // float に通すと 2^24 を超える番号が崩れるので、整数の型は直接読む
                    const Json& acc = doc["accessors"][(size_t)p.integer("indices", 0)];
                    if (acc.integer("componentType", 0) == 5125 && acc.has("bufferView") && !acc["sparse"].isObject()) {
                        const unsigned char* bp; size_t len, stride;
                        view(acc.integer("bufferView", 0), bp, len, stride);
                        bp += (size_t)acc.num("byteOffset", 0);
                        size_t cnt = (size_t)acc.num("count", 0);
                        if (stride == 0) stride = 4;
                        raw.resize(cnt);
                        for (size_t i = 0; i < cnt; ++i) std::memcpy(&raw[i], bp + i * stride, 4);
                    } else {
                        raw.resize(f.size());
                        for (size_t i = 0; i < f.size(); ++i) raw[i] = (uint32_t)f[i];
                    }
                } else {
                    raw.resize(nv);
                    for (size_t i = 0; i < nv; ++i) raw[i] = (uint32_t)i;
                }
                auto push = [&](uint32_t x, uint32_t y, uint32_t z) {
                    if (x >= nv || y >= nv || z >= nv || x == y || y == z || x == z) return;
                    g.idx.push_back(x); g.idx.push_back(y); g.idx.push_back(z);
                };
                if (mode == 4) for (size_t i = 0; i + 2 < raw.size(); i += 3) push(raw[i], raw[i + 1], raw[i + 2]);
                else if (mode == 5) for (size_t i = 0; i + 2 < raw.size(); ++i) {
                    if (i & 1) push(raw[i + 1], raw[i], raw[i + 2]); else push(raw[i], raw[i + 1], raw[i + 2]);
                }
                else for (size_t i = 1; i + 1 < raw.size(); ++i) push(raw[0], raw[i], raw[i + 1]);
                if (g.idx.empty()) continue;
                g.material = p.integer("material", -1);
                prims.push_back(std::move(g));
            }
            a.meshes.push_back(std::move(prims));
        }
        if (skippedModes) logMessage("⚠️ glTF: skipped " + std::to_string(skippedModes) + " point / line primitives");
        return true;
    }

    void buildNodes(GltfAsset& a) {
        for (auto& n : doc["nodes"].array()) {
            GNode g;
            g.name = n.str("name");
            g.mesh = n.integer("mesh", -1);
            g.camera = n.integer("camera", -1);
            g.light = n["extensions"]["KHR_lights_punctual"].integer("light", -1);
            for (auto& c : n["children"].array()) g.children.push_back((int)c.number(-1));
            const Json& m = n["matrix"];
            if (m.isArray() && m.size() == 16) {
                g.hasMatrix = true;
                for (int i = 0; i < 16; ++i) g.matrix.m[i % 4][i / 4] = m[(size_t)i].number(0);   // 列優先
            }
            if (n["translation"].isArray()) g.t = Vec3(n["translation"][0].number(0), n["translation"][1].number(0), n["translation"][2].number(0));
            if (n["scale"].isArray()) g.s = Vec3(n["scale"][0].number(1), n["scale"][1].number(1), n["scale"][2].number(1));
            if (n["rotation"].isArray()) for (int i = 0; i < 4; ++i) g.q[i] = n["rotation"][(size_t)i].number(i == 3 ? 1 : 0);
            a.nodes.push_back(std::move(g));
        }
        const Json& scenes = doc["scenes"];
        int si = doc.integer("scene", 0);
        if (scenes.isArray() && si >= 0 && si < (int)scenes.size()) {
            for (auto& r : scenes[(size_t)si]["nodes"].array()) a.roots.push_back((int)r.number(-1));
        } else {   // シーンが無い: 親を持たないノードをすべて
            std::vector<char> child(a.nodes.size(), 0);
            for (auto& n : a.nodes) for (int c : n.children) if (c >= 0 && c < (int)child.size()) child[c] = 1;
            for (size_t i = 0; i < a.nodes.size(); ++i) if (!child[i]) a.roots.push_back((int)i);
        }
    }

    void buildExtras(GltfAsset& a) {
        for (auto& l : doc["extensions"]["KHR_lights_punctual"]["lights"].array()) {
            GLight g;
            std::string t = l.str("type", "point");
            g.type = t == "directional" ? 0 : (t == "spot" ? 2 : 1);
            if (l["color"].isArray()) g.color = Vec3(l["color"][0].number(1), l["color"][1].number(1), l["color"][2].number(1));
            g.intensity = l.num("intensity", 1);
            g.inner = l["spot"].num("innerConeAngle", 0);
            g.outer = l["spot"].num("outerConeAngle", kPi / 4);
            a.lights.push_back(g);
        }
        for (auto& c : doc["cameras"].array()) {
            GCamera g;
            g.yfov = c["perspective"].num("yfov", 0.8);
            a.cameras.push_back(g);
        }
        for (auto& an : doc["animations"].array()) {
            GClip clip;
            clip.name = an.str("name");
            for (auto& s : an["samplers"].array()) {
                GSampler g; int c1 = 0, c2 = 0;
                accessor(s.integer("input", -1), g.in, c1);
                accessor(s.integer("output", -1), g.out, c2);
                std::string ip = s.str("interpolation", "LINEAR");
                g.interp = ip == "STEP" ? 1 : (ip == "CUBICSPLINE" ? 2 : 0);
                if (!g.in.empty()) clip.duration = std::max(clip.duration, (double)g.in.back());
                clip.samplers.push_back(std::move(g));
            }
            for (auto& ch : an["channels"].array()) {
                GChannel g;
                g.node = ch["target"].integer("node", -1);
                std::string path = ch["target"].str("path");
                g.path = path == "translation" ? 0 : (path == "rotation" ? 1 : (path == "scale" ? 2 : -1));
                g.sampler = ch.integer("sampler", -1);
                if (g.node < 0 || g.path < 0 || g.sampler < 0 || g.sampler >= (int)clip.samplers.size()) continue;
                clip.channels.push_back(g);
            }
            if (!clip.channels.empty()) a.clips.push_back(std::move(clip));
        }
    }
};
}  // namespace

static std::shared_ptr<GltfAsset> loadAssetUncached(const std::string& path, int maxTex, std::string* error) {
    std::string data;
    if (!readFileBytes(path, data)) { if (error) *error = "cannot read " + path; return nullptr; }
    Loader L;
    L.error = error;
    L.maxTex = maxTex;
    size_t slash = path.find_last_of("/\\");
    L.dir = slash == std::string::npos ? std::string() : path.substr(0, slash);
    std::string jsonText, binChunk;
    bool glb = data.size() >= 12 && std::memcmp(data.data(), "glTF", 4) == 0;
    if (glb) {
        // GLB: 12 バイトの見出し + チャンク (JSON, BIN)
        size_t off = 12;
        while (off + 8 <= data.size()) {
            uint32_t len, type;
            std::memcpy(&len, data.data() + off, 4); std::memcpy(&type, data.data() + off + 4, 4);
            if (off + 8 + len > data.size()) break;
            if (type == 0x4E4F534A) jsonText = data.substr(off + 8, len);
            else if (type == 0x004E4942 && binChunk.empty()) binChunk = data.substr(off + 8, len);
            off += 8 + ((len + 3) & ~3u);
        }
        if (jsonText.empty()) { if (error) *error = "GLB: no JSON chunk: " + path; return nullptr; }
    } else {
        jsonText.swap(data);
    }
    std::string perr;
    L.doc = Json::parse(jsonText, &perr);
    if (!L.doc.isObject()) { if (error) *error = "glTF JSON: " + perr; return nullptr; }
    if (L.doc["asset"].str("version", "2.0").compare(0, 1, "2") != 0) { if (error) *error = "only glTF 2.0 is supported"; return nullptr; }
    for (auto& e : L.doc["extensionsRequired"].array()) {
        std::string n = e.string();
        if (n == "KHR_draco_mesh_compression" || n == "EXT_meshopt_compression" || n == "KHR_texture_basisu" || n == "KHR_mesh_quantization")
            logMessage("⚠️ glTF: required extension not supported: " + n);
    }
    // バッファ
    const Json& bufs = L.doc["buffers"];
    L.buffers.resize(bufs.size());
    for (size_t i = 0; i < bufs.size(); ++i) {
        if (bufs[i].has("uri")) {
            if (!L.loadUri(bufs[i].str("uri"), L.buffers[i])) { if (error) *error = "cannot read buffer: " + bufs[i].str("uri"); return nullptr; }
        } else if (glb) {
            L.buffers[i] = binChunk;
        }
    }
    auto a = std::make_shared<GltfAsset>();
    a->path = path;
    L.buildMaterials(*a);
    L.buildMeshes(*a);
    L.buildNodes(*a);
    L.buildExtras(*a);
    if (L.doc["skins"].size() > 0) logMessage("⚠️ glTF: skinning is not supported yet (drawn in the bind pose)");
    return a;
}

std::shared_ptr<GltfAsset> loadGltfAsset(const std::string& path, int maxTextureSize, std::string* error) {
    // 同じファイルは使い回す (アニメーションの各フレーム・リロード時に解析し直さない)
    static std::mutex mu;
    static std::map<std::string, std::weak_ptr<GltfAsset>> cache;
    std::string key = path + "|" + std::to_string(maxTextureSize);
    {
        std::lock_guard<std::mutex> lock(mu);
        auto it = cache.find(key);
        if (it != cache.end()) if (auto sp = it->second.lock()) return sp;
    }
    auto a = loadAssetUncached(path, maxTextureSize, error);
    if (a) { std::lock_guard<std::mutex> lock(mu); cache[key] = a; }
    return a;
}

// ---------------------------------------------------------------- アニメーションの値
static void sampleChannel(const GSampler& s, int comps, double t, double out[4]) {
    const auto& in = s.in;
    size_t n = in.size();
    auto value = [&](size_t k, int c) -> double {
        return s.interp == 2 ? s.out[(k * 3 + 1) * comps + c] : s.out[k * comps + c];
    };
    if (n == 0 || s.out.size() < n * comps * (s.interp == 2 ? 3 : 1)) return;
    if (t <= in[0] || n == 1) { for (int c = 0; c < comps; ++c) out[c] = value(0, c); return; }
    if (t >= in[n - 1]) { for (int c = 0; c < comps; ++c) out[c] = value(n - 1, c); return; }
    size_t k = (size_t)(std::upper_bound(in.begin(), in.end(), (float)t) - in.begin()) - 1;
    double t0 = in[k], t1 = in[k + 1], dt = std::max(t1 - t0, 1e-9), a = (t - t0) / dt;
    if (s.interp == 1) { for (int c = 0; c < comps; ++c) out[c] = value(k, c); return; }
    if (s.interp == 2) {   // CUBICSPLINE (エルミート曲線)
        double a2 = a * a, a3 = a2 * a;
        double h00 = 2 * a3 - 3 * a2 + 1, h10 = a3 - 2 * a2 + a, h01 = -2 * a3 + 3 * a2, h11 = a3 - a2;
        for (int c = 0; c < comps; ++c) {
            double p0 = value(k, c), p1 = value(k + 1, c);
            double m0 = s.out[(k * 3 + 2) * comps + c] * dt, m1 = s.out[((k + 1) * 3) * comps + c] * dt;
            out[c] = h00 * p0 + h10 * m0 + h01 * p1 + h11 * m1;
        }
    } else if (comps == 4) {   // 回転: 球面線形補間
        double q0[4], q1[4], d = 0;
        for (int c = 0; c < 4; ++c) { q0[c] = value(k, c); q1[c] = value(k + 1, c); d += q0[c] * q1[c]; }
        if (d < 0) { d = -d; for (double& v : q1) v = -v; }
        double w0 = 1 - a, w1 = a;
        if (d < 0.9995) { double th = std::acos(std::min(d, 1.0)), st = std::sin(th); w0 = std::sin((1 - a) * th) / st; w1 = std::sin(a * th) / st; }
        for (int c = 0; c < 4; ++c) out[c] = q0[c] * w0 + q1[c] * w1;
    } else {
        for (int c = 0; c < comps; ++c) out[c] = value(k, c) * (1 - a) + value(k + 1, c) * a;
    }
    if (comps == 4) {
        double l = std::sqrt(out[0] * out[0] + out[1] * out[1] + out[2] * out[2] + out[3] * out[3]);
        if (l > 1e-12) for (int c = 0; c < 4; ++c) out[c] /= l;
    }
}

void GltfAsset::worldMatrices(const GClip* clip, double t, std::vector<Mat4>& W, std::vector<char>& reach) const {
    std::vector<GNode> pose;
    const std::vector<GNode>* nodesP = &nodes;
    if (clip) {
        pose = nodes;
        for (auto& ch : clip->channels) {
            if (ch.node >= (int)pose.size()) continue;
            GNode& n = pose[ch.node];
            double v[4] = {0, 0, 0, 1};
            if (ch.path == 1) std::copy(n.q, n.q + 4, v);
            sampleChannel(clip->samplers[ch.sampler], ch.path == 1 ? 4 : 3, t, v);
            n.hasMatrix = false;
            if (ch.path == 0) n.t = Vec3(v[0], v[1], v[2]);
            else if (ch.path == 1) std::copy(v, v + 4, n.q);
            else n.s = Vec3(v[0], v[1], v[2]);
        }
        nodesP = &pose;
    }
    const std::vector<GNode>& N = *nodesP;
    W.assign(N.size(), Mat4());
    reach.assign(N.size(), 0);
    std::function<void(int, const Mat4&, int)> visit = [&](int i, const Mat4& parent, int depth) {
        if (i < 0 || i >= (int)N.size() || reach[i] || depth > 256) return;
        reach[i] = 1;
        const GNode& n = N[i];
        Mat4 local = n.hasMatrix ? n.matrix : translate(n.t) * quatMatrix(n.q) * scaleM(n.s);
        W[i] = parent * local;
        for (int c : n.children) visit(c, W[i], depth + 1);
    };
    for (int r : roots) visit(r, Mat4(), 0);
}

// ---------------------------------------------------------------- 置き方 (インスタンス)
static bool hiddenName(const std::string& name, const std::vector<std::string>& hide) {
    for (auto& h : hide) if (!h.empty() && name.find(h) != std::string::npos) return true;
    return false;
}

bool GltfInstance::hasNodeNamed(const std::string& name) const {
    for (auto& n : asset_->nodes) if (n.name == name) return true;
    return false;
}

GltfInstance::GltfInstance(std::shared_ptr<GltfAsset> asset, GltfOptions opt) : asset_(std::move(asset)), opt_(std::move(opt)) {
    // 隠すノード: 名前が合うノードとその子すべて
    const auto& N = asset_->nodes;
    hidden_.assign(N.size(), 0);
    std::function<void(int, bool, int)> mark = [&](int i, bool h, int depth) {
        if (i < 0 || i >= (int)N.size() || depth > 256) return;
        h = h || hiddenName(N[i].name, opt_.hideNodes);
        if (h) hidden_[i] = 1;
        for (int c : N[i].children) mark(c, h, depth + 1);
    };
    if (!opt_.hideNodes.empty()) for (size_t i = 0; i < N.size(); ++i) mark((int)i, false, 0);
    // 0 秒の姿勢で大きさを測り、fit / anchor の行列を決める (全フレームで同じ倍率)
    const GClip* clip = (opt_.playAnimation && opt_.animationIndex >= 0 && opt_.animationIndex < (int)asset_->clips.size())
                            ? &asset_->clips[opt_.animationIndex] : nullptr;
    std::vector<Mat4> W; std::vector<char> reach;
    asset_->worldMatrices(clip, 0, W, reach);
    AABB b;
    for (size_t i = 0; i < asset_->nodes.size(); ++i) {
        const GNode& n = asset_->nodes[i];
        if (!reach[i] || n.mesh < 0 || n.mesh >= (int)asset_->meshes.size() || hidden_[i]) continue;
        for (auto& p : asset_->meshes[n.mesh]) {
            for (size_t k = 0; k + 2 < p.pos.size(); k += 3) b.grow(W[i].point(Vec3(p.pos[k], p.pos[k + 1], p.pos[k + 2])));
            triangles_ += p.idx.size() / 3;
        }
    }
    if (!b.valid()) { b.lo = Vec3(); b.hi = Vec3(); }
    double s = 1;
    if (opt_.fit > 0) s = opt_.fit / std::max((b.hi - b.lo).maxComp(), 1e-12);
    Vec3 c = b.center();
    if (opt_.anchorBottom) c.y = b.lo.y;
    if (opt_.fit <= 0 && !opt_.anchorBottom) c = Vec3();
    else if (opt_.fit <= 0) c = Vec3(0, b.lo.y, 0);
    fit_ = scaleM(Vec3(s, s, s)) * translate(-c);
    bounds0_.lo = (b.lo - c) * s; bounds0_.hi = (b.hi - c) * s;
}

double GltfInstance::clipDuration() const {
    if (!opt_.playAnimation || opt_.animationIndex < 0 || opt_.animationIndex >= (int)asset_->clips.size()) return 0;
    double sp = std::fabs(opt_.animationSpeed) > 1e-9 ? std::fabs(opt_.animationSpeed) : 1;
    return asset_->clips[opt_.animationIndex].duration / sp;
}

double GltfInstance::localTime(double time) const {
    double d = asset_->clips[opt_.animationIndex].duration;
    double t = time * opt_.animationSpeed;
    if (d <= 0) return 0;
    if (opt_.loop) { t = std::fmod(t, d); if (t < 0) t += d; }
    return std::min(std::max(t, 0.0), d);
}

bool GltfInstance::hasLights() const {
    for (auto& n : asset_->nodes) if (n.light >= 0 && n.light < (int)asset_->lights.size()) return true;
    return false;
}
bool GltfInstance::hasCamera() const {
    for (auto& n : asset_->nodes) if (n.camera >= 0 && n.camera < (int)asset_->cameras.size()) return true;
    return false;
}

HittablePtr GltfInstance::geometry(double time) {
    bool animated = clipDuration() > 0;
    std::lock_guard<std::mutex> lock(mu_);
    if (!animated && staticGeom_) return staticGeom_;
    double lt = animated ? localTime(time) : 0;
    if (animated && cachedGeom_ && lt == cachedTime_) return cachedGeom_;
    const GClip* clip = animated ? &asset_->clips[opt_.animationIndex] : nullptr;
    std::vector<Mat4> W; std::vector<char> reach;
    asset_->worldMatrices(clip, lt, W, reach);
    std::vector<HittablePtr> parts;
    for (size_t i = 0; i < asset_->nodes.size(); ++i) {
        const GNode& n = asset_->nodes[i];
        if (!reach[i] || n.mesh < 0 || n.mesh >= (int)asset_->meshes.size() || hidden_[i]) continue;
        Mat4 M = fit_ * W[i];
        Mat4 Minv = M.inverse();
        for (auto& p : asset_->meshes[n.mesh]) {
            auto tm = std::make_shared<TriangleMesh>();
            size_t nv = p.pos.size() / 3;
            tm->pos.resize(nv);
            for (size_t k = 0; k < nv; ++k) tm->pos[k] = M.point(Vec3(p.pos[3 * k], p.pos[3 * k + 1], p.pos[3 * k + 2]));
            if (!p.nrm.empty()) {
                tm->nrm.resize(nv);
                for (size_t k = 0; k < nv; ++k) {
                    Vec3 nn = Minv.normalByInverse(Vec3(p.nrm[3 * k], p.nrm[3 * k + 1], p.nrm[3 * k + 2]));
                    tm->nrm[k] = nn.length2() > 1e-24 ? nn.normalized() : Vec3(0, 1, 0);
                }
            }
            if (!p.uv.empty()) tm->uv.assign(p.uv.begin(), p.uv.end());
            tm->idx = p.idx;
            if (opt_.useFileMaterials || !opt_.overrideMaterial)
                tm->mat = (p.material >= 0 && p.material < (int)asset_->materials.size()) ? asset_->materials[p.material].get() : &asset_->defaultMaterial;
            else
                tm->mat = opt_.overrideMaterial;
            tm->build();
            parts.push_back(tm);
        }
    }
    HittablePtr g = std::make_shared<BVH>(parts);
    if (animated) { cachedGeom_ = g; cachedTime_ = lt; } else staticGeom_ = g;
    return g;
}

void GltfInstance::lights(double time, const Mat4& toScene, std::vector<Light>& out) const {
    bool animated = clipDuration() > 0;
    const GClip* clip = animated ? &asset_->clips[opt_.animationIndex] : nullptr;
    std::vector<Mat4> W; std::vector<char> reach;
    asset_->worldMatrices(clip, animated ? localTime(time) : 0, W, reach);
    for (size_t i = 0; i < asset_->nodes.size(); ++i) {
        const GNode& n = asset_->nodes[i];
        if (!reach[i] || n.light < 0 || n.light >= (int)asset_->lights.size()) continue;
        const GLight& g = asset_->lights[n.light];
        Mat4 M = toScene * fit_ * W[i];
        double scale = std::cbrt(std::fabs(M.m[0][0] * (M.m[1][1] * M.m[2][2] - M.m[1][2] * M.m[2][1])
                                         - M.m[0][1] * (M.m[1][0] * M.m[2][2] - M.m[1][2] * M.m[2][0])
                                         + M.m[0][2] * (M.m[1][0] * M.m[2][1] - M.m[1][1] * M.m[2][0])));
        Light L;
        L.color = g.color;
        L.pos = M.point(Vec3());
        Vec3 fwd = M.dir(Vec3(0, 0, -1)).normalized();
        L.castShadows = true;
        if (g.type == 0) {
            // 照度 (lux)。Blender などは W/m² × 683 で書き出すので、大きい値は戻す
            L.kind = Light::Kind::Directional;
            L.intensity = g.intensity > 20 ? g.intensity / 683.0 : g.intensity;
            L.dir = -fwd;
        } else {
            // 光度 (cd)。大きい値は W に戻す (683 / 4π)。モデルを縮めた分だけ距離も縮むので scale² を掛ける
            double I = g.intensity > 500 ? g.intensity / 54.35 : g.intensity;
            L.intensity = I * scale * scale;
            if (g.type == 2) {
                L.kind = Light::Kind::Spot;
                L.dir = fwd;
                L.spotAngle = g.inner * 180 / kPi;
                L.spotFalloff = std::max(0.5, (g.outer - g.inner) * 180 / kPi);
            } else {
                L.kind = Light::Kind::Point;
            }
        }
        out.push_back(L);
    }
}

bool GltfInstance::camera(double time, const Mat4& toScene, Vec3& pos, Vec3& target, Vec3& up, double& fovDeg) const {
    bool animated = clipDuration() > 0;
    const GClip* clip = animated ? &asset_->clips[opt_.animationIndex] : nullptr;
    std::vector<Mat4> W; std::vector<char> reach;
    asset_->worldMatrices(clip, animated ? localTime(time) : 0, W, reach);
    for (size_t i = 0; i < asset_->nodes.size(); ++i) {
        const GNode& n = asset_->nodes[i];
        if (!reach[i] || n.camera < 0 || n.camera >= (int)asset_->cameras.size()) continue;
        Mat4 M = toScene * fit_ * W[i];
        pos = M.point(Vec3());
        Vec3 f = M.dir(Vec3(0, 0, -1)).normalized();
        up = M.dir(Vec3(0, 1, 0)).normalized();
        double dist = std::max((pos - bounds0_.center()).length(), 1.0);
        target = pos + f * dist;
        fovDeg = asset_->cameras[n.camera].yfov * 180 / kPi;
        return true;
    }
    return false;
}

}  // namespace rt
