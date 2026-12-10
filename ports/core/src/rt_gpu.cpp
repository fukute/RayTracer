// =====================================================================
// rt_gpu.cpp — シーンを GPU 用に「焼く」(三角形 + BVH + 材質・光源・空・カメラの数の並び)
// Bakes a scene for the GPU path tracer (ports/qt/gpu/pathtrace.comp): triangles + BVH and packed
// materials, textures, lights, sky and camera. The GPU follows the same rules as the CPU tracer.
// =====================================================================
#include <algorithm>
#include <cstring>
#include <map>
#include <thread>
#include "rt_internal.h"

namespace rt {

static float bitsOf(int v) { float f; std::memcpy(&f, &v, 4); return f; }

namespace {
struct Packer {
    GpuScene& g;
    std::map<const Material*, int> matIndex;
    std::map<const void*, int> texIndex;

    explicit Packer(GpuScene& gs) : g(gs) {}

    // ---------------------------------------------------------------- 画像
    int addImageRGB(const TexDesc& d) {
        auto it = texIndex.find(d.key);
        if (it != texIndex.end()) return it->second;
        int id = (int)(g.textures.size() / 12);
        size_t off = g.texels.size();
        g.texels.resize(off + (size_t)d.w * d.h);
        for (size_t i = 0, n = (size_t)d.w * d.h; i < n; ++i) {
            unsigned c[3];
            for (int k = 0; k < 3; ++k) c[k] = (unsigned)std::min(255.0f, std::max(0.0f, (*d.rgb)[3 * i + k] * 255.0f + 0.5f));
            g.texels[off + i] = c[0] | (c[1] << 8) | (c[2] << 16) | (255u << 24);
        }
        // JSON の画像: v を上下反転、拡大・ずらし、繰り返し方は 3 つ共通、最近傍
        int flags = d.wrap | (d.wrap << 2) | (1 << 4) | (1 << 5);
        float h[12] = {bitsOf((int)off), bitsOf(d.w), bitsOf(d.h), bitsOf(flags),
                       (float)d.su, 0, (float)d.ou, 0,
                       0, (float)d.sv, (float)d.ov, 0};
        g.textures.insert(g.textures.end(), h, h + 12);
        texIndex[d.key] = id;
        return id;
    }
    int addTexRef(const TexRef& r) {
        if (!r) return -1;
        const void* key = r.img.get();
        // 同じ画像でも、拡大・回転・繰り返し方が違えば別の見出しにする (画素は共有)
        size_t off;
        auto it = texIndex.find(key);
        if (it != texIndex.end()) {
            int bits; std::memcpy(&bits, &g.textures[(size_t)it->second * 12], 4);
            off = (size_t)bits;
        } else {
            off = g.texels.size();
            const RGBAImage& im = *r.img;
            g.texels.resize(off + (size_t)im.w * im.h);
            std::memcpy(&g.texels[off], im.px.data(), (size_t)im.w * im.h * 4);
        }
        int id = (int)(g.textures.size() / 12);
        if (it == texIndex.end()) texIndex[key] = id;
        int flags = r.wrapS | (r.wrapT << 2) | (r.nearest ? 1 << 4 : 0);
        float h[12] = {bitsOf((int)off), bitsOf(r.img->w), bitsOf(r.img->h), bitsOf(flags),
                       (float)r.m[0], (float)r.m[1], (float)r.m[2], 0,
                       (float)r.m[3], (float)r.m[4], (float)r.m[5], 0};
        g.textures.insert(g.textures.end(), h, h + 12);
        return id;
    }

    // ---------------------------------------------------------------- 材質 (vec4 × 10)
    int material(const Material* m) {
        static Material fallback = [] { Material f; f.albedo = makeSolid(Vec3(0.7, 0.7, 0.7)); return f; }();
        if (!m) m = &fallback;
        auto it = matIndex.find(m);
        if (it != matIndex.end()) return it->second;
        int id = (int)(g.materials.size() / 40);
        float v[40] = {};
        v[0] = (float)(int)m->kind;
        // 地の色の模様
        TexDesc d;
        int texType = 0, texId = -1;
        Vec3 a(1, 1, 1), b;
        double scale = 1, width = 0;
        if (m->albedo && describeTexture(m->albedo.get(), d)) {
            texType = d.type; a = d.a; b = d.b; scale = d.scale; width = d.width;
            if (d.type == 3) texId = addImageRGB(d);
        }
        if (m->kind == Material::Kind::Glass) { texType = 0; a = m->glassColor; }
        v[1] = (float)texType; v[2] = bitsOf(texId); v[3] = (float)m->fuzz;
        v[4] = (float)a.x; v[5] = (float)a.y; v[6] = (float)a.z; v[7] = (float)m->reflectivity;
        v[8] = (float)b.x; v[9] = (float)b.y; v[10] = (float)b.z; v[11] = (float)scale;
        v[12] = (float)m->emission.x; v[13] = (float)m->emission.y; v[14] = (float)m->emission.z; v[15] = (float)width;
        v[16] = (float)m->specular.x; v[17] = (float)m->specular.y; v[18] = (float)m->specular.z; v[19] = (float)m->shininess;
        // 粗さ (PBR)
        double rough = 0.5; int roughTex = -1;
        if (m->roughness && describeTexture(m->roughness.get(), d)) {
            if (d.type == 3) roughTex = addImageRGB(d); else rough = d.a.x;
        }
        v[20] = (float)m->phongReflect; v[21] = (float)m->metallic; v[22] = (float)rough; v[23] = bitsOf(roughTex);
        v[24] = (float)m->ior; v[25] = 0; v[26] = 0; v[27] = 0.5f;
        v[36] = 1; v[37] = bitsOf(-1);
        v[32] = bitsOf(-1); v[33] = bitsOf(-1); v[34] = 1; v[35] = bitsOf(-1);
        if (m->kind == Material::Kind::GLTF && m->gltf) {
            const GltfMat& gm = *m->gltf;
            v[1] = 3; v[2] = bitsOf(addTexRef(gm.baseTex));
            v[4] = (float)gm.baseColor.x; v[5] = (float)gm.baseColor.y; v[6] = (float)gm.baseColor.z;
            v[12] = (float)gm.emissive.x; v[13] = (float)gm.emissive.y; v[14] = (float)gm.emissive.z;
            v[21] = (float)gm.metallic; v[22] = (float)gm.roughness;
            v[24] = (float)gm.ior; v[26] = (float)gm.alphaMode; v[27] = (float)gm.cutoff;
            v[28] = (float)gm.transmission; v[29] = (float)gm.clearcoat; v[30] = (float)gm.clearcoatRoughness;
            v[31] = (float)((gm.unlit ? 1 : 0) | (gm.tintByAlpha ? 2 : 0));
            v[32] = bitsOf(addTexRef(gm.mrTex)); v[33] = bitsOf(addTexRef(gm.normalTex));
            v[34] = (float)gm.normalScale; v[35] = bitsOf(addTexRef(gm.emissiveTex));
            v[36] = (float)gm.baseAlpha; v[37] = bitsOf(addTexRef(gm.transmissionTex));
        }
        g.materials.insert(g.materials.end(), v, v + 40);
        matIndex[m] = id;
        return id;
    }
};

// ---------------------------------------------------------------- 三角形の BVH (SAH・ビン分割)
struct TriBuild {
    std::vector<AABB> box;
    std::vector<Vec3> cen;
    std::vector<uint32_t> order;
    std::vector<float>& out;
    explicit TriBuild(std::vector<float>& o) : out(o) {}

    int node(int begin, int end) {
        int id = (int)(out.size() / 8);
        out.resize(out.size() + 8);
        AABB b, cb;
        for (int i = begin; i < end; ++i) { b.grow(box[order[i]]); cb.grow(cen[order[i]]); }
        auto write = [&](int a, int c) {
            float* p = &out[(size_t)id * 8];
            p[0] = (float)b.lo.x; p[1] = (float)b.lo.y; p[2] = (float)b.lo.z; p[3] = bitsOf(a);
            p[4] = (float)b.hi.x; p[5] = (float)b.hi.y; p[6] = (float)b.hi.z; p[7] = bitsOf(c);
        };
        int n = end - begin;
        if (n <= 4) { write(begin, n); return id; }
        // SAH: 3 軸 × 12 ビンで、表面積 × 数が最小になる分け方
        const int NB = 12;
        double bestCost = 1e300; int bestAxis = -1, bestSplit = 0;
        Vec3 ext = cb.hi - cb.lo;
        for (int ax = 0; ax < 3; ++ax) {
            if (ext[ax] < 1e-12) continue;
            AABB bb[NB]; int cnt[NB] = {};
            for (int i = begin; i < end; ++i) {
                int k = std::min(NB - 1, (int)((cen[order[i]][ax] - cb.lo[ax]) / ext[ax] * NB));
                bb[k].grow(box[order[i]]); ++cnt[k];
            }
            auto area = [](const AABB& a) { if (!a.valid()) return 0.0; Vec3 e = a.hi - a.lo; return e.x * e.y + e.y * e.z + e.z * e.x; };
            for (int s = 1; s < NB; ++s) {
                AABB l, r; int nl = 0, nr = 0;
                for (int k = 0; k < s; ++k) { if (cnt[k]) l.grow(bb[k]); nl += cnt[k]; }
                for (int k = s; k < NB; ++k) { if (cnt[k]) r.grow(bb[k]); nr += cnt[k]; }
                if (!nl || !nr) continue;
                double c = area(l) * nl + area(r) * nr;
                if (c < bestCost) { bestCost = c; bestAxis = ax; bestSplit = s; }
            }
        }
        int mid;
        if (bestAxis < 0) {
            mid = (begin + end) / 2;
        } else {
            auto it = std::partition(order.begin() + begin, order.begin() + end, [&](uint32_t t) {
                int k = std::min(NB - 1, (int)((cen[t][bestAxis] - cb.lo[bestAxis]) / ext[bestAxis] * NB));
                return k < bestSplit;
            });
            mid = (int)(it - order.begin());
            if (mid == begin || mid == end) mid = (begin + end) / 2;
        }
        int l = node(begin, mid);
        int r = node(mid, end);
        (void)l;
        write(r, -1);    // 左の子はすぐ次 (id + 1)、右の子の番号と「内側の節」の印 (-1)
        return id;
    }
};
}  // namespace

bool bakeGpuScene(const Scene& scene, const RenderRequest& req, GpuScene& g, std::string* error) {
    g = GpuScene();
    int W, H, spp;
    resolveSize(scene, req, W, H, spp);
    g.width = W; g.height = H; g.samplesPerPixel = spp;
    auto world = std::make_shared<World>();
    buildWorld(scene, req.time, *world, (double)W / H);
    g.maxDepth = std::min(world->maxDepth, 64);
    g.internal = world;

    // 形を三角形に
    TriSink sink;
    if (world->bvh) world->bvh->tessellate(sink, Mat4(), Mat4());
    size_t nt = sink.triangles();
    g.triangleCount = nt;
    Packer pk(g);
    std::vector<int> mats(nt);
    for (size_t t = 0; t < nt; ++t) mats[t] = pk.material(sink.mat[t] ? sink.mat[t] : nullptr);

    // BVH
    TriBuild tb(g.bvh);
    tb.box.resize(nt); tb.cen.resize(nt); tb.order.resize(nt);
    for (size_t t = 0; t < nt; ++t) {
        AABB b;
        for (int k = 0; k < 3; ++k) b.grow(Vec3(sink.pos[9 * t + 3 * k], sink.pos[9 * t + 3 * k + 1], sink.pos[9 * t + 3 * k + 2]));
        b.lo = b.lo - Vec3(1e-6, 1e-6, 1e-6); b.hi = b.hi + Vec3(1e-6, 1e-6, 1e-6);
        tb.box[t] = b; tb.cen[t] = b.center(); tb.order[t] = (uint32_t)t;
    }
    if (nt) tb.node(0, (int)nt);

    // 三角形 (BVH の順に並べ直す)。vec4 × 7: p0+mat, p1, p2, n0+u0, n1+u1, n2+u2, (v0, v1, v2, -)
    g.triangles.resize(nt * 28);
    for (size_t i = 0; i < nt; ++i) {
        size_t t = tb.order[i];
        float* o = &g.triangles[i * 28];
        for (int k = 0; k < 3; ++k) {
            o[4 * k] = sink.pos[9 * t + 3 * k]; o[4 * k + 1] = sink.pos[9 * t + 3 * k + 1]; o[4 * k + 2] = sink.pos[9 * t + 3 * k + 2];
            o[12 + 4 * k] = sink.nrm[9 * t + 3 * k]; o[12 + 4 * k + 1] = sink.nrm[9 * t + 3 * k + 1]; o[12 + 4 * k + 2] = sink.nrm[9 * t + 3 * k + 2];
            o[12 + 4 * k + 3] = sink.uv[6 * t + 2 * k];
            o[24 + k] = sink.uv[6 * t + 2 * k + 1];
        }
        o[3] = bitsOf(mats[t]); o[7] = bitsOf((int)i); o[11] = 0; o[27] = 0;
    }

    // 無限平面
    for (auto& p : world->unbounded) {
        // 平面は「原点からの位置・法線」を当たり判定で調べる (Plane は rt_geometry.cpp の中だけの型)
        Ray r1{Vec3(0, 1e4, 0), Vec3(0, -1, 0)}, r2{Vec3(0, -1e4, 0), Vec3(0, 1, 0)};
        Hit h;
        bool ok = p->hit(r1, 0, kInf, h) || p->hit(r2, 0, kInf, h);
        if (!ok) { Ray r3{Vec3(1e4, 0, 0), Vec3(-1, 0, 0)}; ok = p->hit(r3, 0, kInf, h); }
        if (!ok) { Ray r4{Vec3(0, 0, 1e4), Vec3(0, 0, -1)}; ok = p->hit(r4, 0, kInf, h); }
        if (!ok) continue;
        Vec3 n = h.front ? h.n : -h.n;
        int mi = pk.material(h.mat);
        float v[8] = {(float)h.p.x, (float)h.p.y, (float)h.p.z, bitsOf(mi), (float)n.x, (float)n.y, (float)n.z, 0};
        g.planes.insert(g.planes.end(), v, v + 8);
    }

    // 光源 (vec4 × 4): kind, intensity, radius, castShadows / color, spotAngle / pos, spotFalloff / dir
    for (auto& L : world->lights) {
        float v[16] = {(float)(int)L.kind, (float)L.intensity, (float)L.radius, L.castShadows ? 1.f : 0.f,
                       (float)L.color.x, (float)L.color.y, (float)L.color.z, (float)L.spotAngle,
                       (float)L.pos.x, (float)L.pos.y, (float)L.pos.z, (float)L.spotFalloff,
                       (float)L.dir.x, (float)L.dir.y, (float)L.dir.z, 0};
        g.lights.insert(g.lights.end(), v, v + 16);
    }

    // 空
    const Sky& sk = world->sky;
    int st = sk.type == "color" ? 1 : (sk.type == "gradient" ? 2 : (sk.type == "procedural" ? 3 : 0));
    float sv[12] = {(float)st, (float)sk.intensity, (float)sk.lightScale, (float)sk.fogDensity,
                    (float)sk.top.x, (float)sk.top.y, (float)sk.top.z, 0,
                    (float)sk.bottom.x, (float)sk.bottom.y, (float)sk.bottom.z, 0};
    std::memcpy(g.sky, sv, sizeof sv);

    // カメラ
    const Camera& c = world->camera;
    Vec3 cv[6] = {c.origin, c.lowerLeft, c.horizontal, c.vertical, c.u, c.v};
    for (int i = 0; i < 6; ++i) { g.camera[4 * i] = (float)cv[i].x; g.camera[4 * i + 1] = (float)cv[i].y; g.camera[4 * i + 2] = (float)cv[i].z; }
    g.camera[3] = (float)c.lensRadius;

    g.lightCount = g.lights.size() / 16;
    g.planeCount = g.planes.size() / 8;

    // 空の材質の代わり (三角形が 1 つも無いときも、配列は空にしない: GPU の都合)
    if (g.materials.empty()) { Material m; m.albedo = makeSolid(Vec3(0.7, 0.7, 0.7)); pk.material(&m); }
    if (g.textures.empty()) g.textures.assign(12, 0.f);
    if (g.texels.empty()) g.texels.assign(1, 0xFFFFFFFFu);
    if (g.bvh.empty()) { float e[8] = {1, 1, 1, bitsOf(0), -1, -1, -1, bitsOf(0)}; g.bvh.assign(e, e + 8); }
    if (g.triangles.empty()) g.triangles.assign(28, 0.f);
    if (g.lights.empty()) g.lights.assign(16, 0.f);
    if (g.planes.empty()) g.planes.assign(8, 0.f);
    (void)error;
    return true;
}

Image resolveGpuImage(const GpuScene& g, const RenderRequest& req, const std::vector<float>& sums, int samples) {
    Image img;
    img.width = g.width; img.height = g.height;
    const size_t N = (size_t)g.width * g.height;
    img.rgb.assign(N * 3, 0.f);
    if (sums.size() < N * 4 || samples <= 0) return img;
    std::vector<float> var(N);
    for (size_t p = 0; p < N; ++p) {
        double r = sums[4 * p] / samples, gg = sums[4 * p + 1] / samples, b = sums[4 * p + 2] / samples;
        img.rgb[3 * p] = (float)r; img.rgb[3 * p + 1] = (float)gg; img.rgb[3 * p + 2] = (float)b;
        double m = (r + gg + b) / 3, v = std::max(0.0, sums[4 * p + 3] / samples - m * m);
        var[p] = (float)(v / samples);
    }
    if (req.denoise && g.internal) {
        int threads = req.threads > 0 ? req.threads : (int)std::max(1u, std::thread::hardware_concurrency());
        const World& w = *std::static_pointer_cast<World>(g.internal);
        Features f;
        computeFeatures(w, g.width, g.height, threads, f);
        denoiseImage(img.rgb, var, f, g.width, g.height, threads);
    }
    return img;
}

}  // namespace rt
