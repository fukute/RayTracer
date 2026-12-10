// =====================================================================
// rt_render.cpp — パストレーサ本体 (光の計算)・並列化・トーンマップ・PNG 保存
// The path tracer (same light transport as the Swift version), threading, tone mapping and PNG output.
// =====================================================================
#include <cstring>
#include <fstream>
#include <mutex>
#include <thread>
#include "rt_internal.h"

namespace rt {

void buildWorld(const Scene& s, double time, World& w, double aspect);

// ---------------------------------------------------------------- 光の計算 (次のイベント推定つき)
static Vec3 cookTorranceP(const Vec3& n, const Vec3& L, const Vec3& V, const Vec3& albedo, double metallic, double rough) {
    Vec3 H = (L + V).normalized();
    double nV = std::max(0.001, n.dot(V)), nL = std::max(0.001, n.dot(L));
    double nH = std::max(0.0, n.dot(H)), vH = std::max(0.0, V.dot(H));
    double a = rough * rough, a2 = a * a;
    double den = nH * nH * (a2 - 1) + 1;
    double D = a2 / (kPi * den * den + 1e-7);
    double k = (rough + 1) * (rough + 1) / 8;
    double G = (nV / (nV * (1 - k) + k)) * (nL / (nL * (1 - k) + k));
    Vec3 f0 = Vec3(0.04, 0.04, 0.04) * (1 - metallic) + albedo * metallic;
    Vec3 F = f0 + (Vec3(1, 1, 1) - f0) * std::pow(1 - vH, 5);
    Vec3 spec = F * std::min(D * G / (4 * nV * nL + 1e-7), 50.0);
    Vec3 kD = (Vec3(1, 1, 1) - F) * (1 - metallic);
    return kD * albedo + spec * kPi;    // このレンダラの拡散 (albedo·nL) と同じ尺度にそろえる (π 倍)
}

static Vec3 cookTorrance(const Hit& h, const Vec3& L, const Vec3& V, const Material& m) {
    const Vec3& n = h.n;
    Vec3 H = (L + V).normalized();
    double nV = std::max(0.001, n.dot(V)), nL = std::max(0.001, n.dot(L));
    double nH = std::max(0.0, n.dot(H)), vH = std::max(0.0, V.dot(H));
    double rough = m.roughness ? m.roughness->sample(h.u, h.v, h.p).x : 0.5;
    double r2 = rough * rough;
    double den = nH * nH * (r2 - 1) + 1;
    double D = r2 / (kPi * den * den + 1e-7);
    double k = (rough + 1) * (rough + 1) / 8;
    double G = (nV / (nV * (1 - k) + k)) * (nL / (nL * (1 - k) + k));
    Vec3 albedo = m.albedoAt(h);
    Vec3 f0 = m.metallic > 0.5 ? albedo : Vec3(0.04, 0.04, 0.04);
    Vec3 F = f0 + (Vec3(1, 1, 1) - f0) * std::pow(1 - vH, 5);
    Vec3 spec = F * (D * G / (4 * nV * nL + 1e-7));
    Vec3 kD = (Vec3(1, 1, 1) - F) * (1 - m.metallic);
    return kD * albedo / kPi + spec;
}

static Vec3 directLight(const World& w, const Hit& h, const Material& m, const Vec3& V, Rng& rng) {
    Vec3 res;
    for (const Light& l : w.lights) {
        LightSample s;
        if (l.kind == Light::Kind::Ambient) {
            // 環境光: Swift 版と同じく「真上から当たる光」として各材質の式に入れ、さらに地の色×環境光を足す
            s.color = l.color * l.intensity; s.dir = h.n;
            res += l.color * l.intensity * m.albedoAt(h);
        } else {
            s = l.illuminate(h.p, w, rng);
        }
        if (s.inShadow) continue;
        double nL = std::max(0.0, h.n.dot(s.dir));
        if (nL <= 0) continue;
        switch (m.kind) {
        case Material::Kind::Phong: {
            Vec3 diff = m.albedoAt(h) * nL;
            double sp = std::pow(std::max(0.0, reflect(-s.dir, h.n).dot(V)), m.shininess);
            res += (diff + m.specular * sp) * s.color;
            break;
        }
        case Material::Kind::PBR:
            res += cookTorrance(h, s.dir, V, m) * s.color * nL;
            break;
        case Material::Kind::GLTF: {
            if (m.gltf->unlit) break;
            Vec3 base; double a, metal, rough;
            m.gltfAt(h, base, a, metal, rough);
            double trans = m.gltf->transmission * (1 - metal);     // 透ける分は表面で散らない
            if (trans > 0) base = base * (1 - trans);
            res += cookTorranceP(h.n, s.dir, V, base, metal, rough) * s.color * nL;
            break;
        }
        case Material::Kind::Metal:     // 完全な鏡 (fuzz=0) は拡散の成分なし
            res += m.albedoAt(h) * s.color * (nL * 0.3 * m.fuzz);
            break;
        default:
            res += m.albedoAt(h) * s.color * nL;
        }
    }
    return res;
}

static Vec3 radiance(const World& w, Ray ray, Rng& rng) {
    Vec3 L, throughput(1, 1, 1);
    for (int depth = 0; depth < w.maxDepth; ++depth) {
        Hit h;
        if (!w.hit(ray, 1e-4, kInf, h)) {
            double s = depth > 0 ? w.sky.lightScale : 1.0;     // 2 回目以降は空の照明の強さを調整
            return L + throughput * (w.sky.background(ray.d) * s);
        }
        // 霧: 当たるまでの距離に応じて空の色へ近づける (この面から先の光すべてに掛かる)
        double fog = w.sky.fogDensity > 0 ? 1 - std::exp(-w.sky.fogDensity * h.t) : 0;
        Vec3 fogColor = fog > 0 ? w.sky.background(ray.d) : Vec3();
        const Material& m = *h.mat;
        Vec3 Le = m.emitted(h);
        Vec3 att; Ray next;
        if (!m.scatter(ray, h, rng, att, next)) {
            return L + throughput * (Le * (1 - fog) + fogColor * fog);
        }
        Vec3 local = Le + directLight(w, h, m, -ray.d, rng);
        // 霧のかかり方は Swift 版 (再帰で各段に掛ける) と同じ:  out = (1-f)·(local + att·in) + f·fog
        L += throughput * (local * (1 - fog) + fogColor * fog);
        throughput = throughput * att * (1 - fog);
        if (depth >= 3) {   // ロシアンルーレット: 暗くなった光は確率で打ち切る (平均は変わらない)
            double p = std::min(att.maxComp(), 0.95);
            if (rng.uniform() > p) return L;
            throughput = throughput / p;
        }
        ray = next;
    }
    return L;
}

// ---------------------------------------------------------------- 描画 (タイル分割・複数スレッド)
Image Renderer::render(const Scene& scene, const RenderRequest& req,
                       const std::function<void(double, const Image*)>& progress, const std::atomic<bool>* cancel) {
    const RenderSettings& st = scene.settings();
    int W = st.width, H = st.height, spp = st.samplesPerPixel;
    if (req.quality == Quality::Preview) { W = std::max(1, W / 4); H = std::max(1, H / 4); spp = 4; }
    if (req.quality == Quality::Medium) { W = std::max(1, W / 2); H = std::max(1, H / 2); spp = 16; }
    if (req.width > 0) W = req.width;
    if (req.height > 0) H = req.height;
    if (req.samplesPerPixel > 0) spp = req.samplesPerPixel;

    World world;
    buildWorld(scene, req.time, world, (double)W / H);

    Image out; out.width = W; out.height = H; out.rgb.assign((size_t)W * H * 3, 0.f);
    std::vector<double> acc((size_t)W * H * 3, 0.0);
    int threads = req.threads > 0 ? req.threads : (int)std::max(1u, std::thread::hardware_concurrency());
    const int tile = 16, tx = (W + tile - 1) / tile, ty = (H + tile - 1) / tile, tiles = tx * ty;

    // 1 回目は 1 サンプル (すぐ絵が出る)、その後は倍々に増やす
    std::vector<int> schedule;
    for (int rest = spp, n = 1; rest > 0;) {
        int k = std::min(n, rest); schedule.push_back(k); rest -= k;
        if (schedule.size() >= 2) n = std::min(n * 2, std::max(2, spp / 16));
    }
    int done = 0;
    uint64_t seedBase = 0x1234567ull;
    for (size_t round = 0; round < schedule.size(); ++round) {
        if (cancel && cancel->load()) break;
        int n = schedule[round];
        std::atomic<int> next{0}, finished{0};
        std::mutex progMu;
        auto worker = [&](int id) {
            Rng rng(seedBase + (uint64_t)round * 7919 + (uint64_t)id * 104729);
            for (;;) {
                int ti = next.fetch_add(1);
                if (ti >= tiles) break;
                if (cancel && cancel->load()) break;
                int x0 = (ti % tx) * tile, y0 = (ti / tx) * tile;
                for (int y = y0; y < std::min(y0 + tile, H); ++y)
                    for (int x = x0; x < std::min(x0 + tile, W); ++x) {
                        Vec3 sum;
                        for (int s = 0; s < n; ++s) {
                            double u = (x + rng.uniform()) / W, v = (y + rng.uniform()) / H;
                            Vec3 c = radiance(world, world.camera.ray(u, 1 - v, rng), rng);
                            if (c.finite()) sum += c;
                        }
                        size_t i = ((size_t)y * W + x) * 3;
                        acc[i] += sum.x; acc[i + 1] += sum.y; acc[i + 2] += sum.z;
                    }
                int f = ++finished;
                if (progress && (f % std::max(1, tiles / 20) == 0)) {
                    std::lock_guard<std::mutex> lock(progMu);
                    progress(std::min(0.999, (done + n * (double)f / tiles) / spp), nullptr);
                }
            }
        };
        std::vector<std::thread> pool;
        for (int t = 0; t < threads; ++t) pool.emplace_back(worker, t);
        for (auto& th : pool) th.join();
        if (cancel && cancel->load()) break;
        done += n;
        for (size_t i = 0; i < acc.size(); ++i) out.rgb[i] = (float)(acc[i] / done);
        if (progress) progress((double)done / spp, &out);
    }
    if (done > 0) for (size_t i = 0; i < acc.size(); ++i) out.rgb[i] = (float)(acc[i] / done);
    return out;
}

// ---------------------------------------------------------------- トーンマップ・ガンマ → 8 bit
std::vector<unsigned char> toRGBA8(const Image& img, const RenderSettings& st) {
    std::vector<unsigned char> o((size_t)img.width * img.height * 4);
    const double g = st.gamma > 0 ? 1.0 / st.gamma : 1.0;
    for (size_t i = 0, n = (size_t)img.width * img.height; i < n; ++i) {
        Vec3 c(img.rgb[3 * i], img.rgb[3 * i + 1], img.rgb[3 * i + 2]);
        if (!c.finite()) c = Vec3();
        if (st.toneMapping == "reinhard") c = c / (c + Vec3(1, 1, 1));
        else if (st.toneMapping == "aces") {
            const double a = 2.51, b = 0.03, cc = 2.43, d = 0.59, e = 0.14;
            Vec3 num = c * (c * a + Vec3(b, b, b)), den = c * (c * cc + Vec3(d, d, d)) + Vec3(e, e, e);
            c = num / den;
        }
        for (int k = 0; k < 3; ++k) {
            double v = std::min(1.0, std::max(0.0, c[k]));
            v = std::pow(v, g);
            o[4 * i + k] = (unsigned char)std::min(255, (int)(v * 255.999));
        }
        o[4 * i + 3] = 255;
    }
    return o;
}

// ---------------------------------------------------------------- PNG (無圧縮の deflate ブロック)
static uint32_t crc32(const unsigned char* d, size_t n, uint32_t c = 0xFFFFFFFFu) {
    static uint32_t table[256]; static bool init = false;
    if (!init) {
        for (uint32_t i = 0; i < 256; ++i) { uint32_t r = i; for (int k = 0; k < 8; ++k) r = (r & 1) ? 0xEDB88320u ^ (r >> 1) : r >> 1; table[i] = r; }
        init = true;
    }
    for (size_t i = 0; i < n; ++i) c = table[(c ^ d[i]) & 0xFF] ^ (c >> 8);
    return c;
}

bool writePNG(const std::string& path, int w, int h, const std::vector<unsigned char>& rgba) {
    if (w <= 0 || h <= 0 || rgba.size() < (size_t)w * h * 4) return false;
    std::vector<unsigned char> raw;                       // 各行の先頭にフィルタ番号 0
    raw.reserve((size_t)(w * 4 + 1) * h);
    for (int y = 0; y < h; ++y) { raw.push_back(0); raw.insert(raw.end(), rgba.begin() + (size_t)y * w * 4, rgba.begin() + (size_t)(y + 1) * w * 4); }
    std::vector<unsigned char> z{0x78, 0x01};             // zlib ヘッダ
    uint32_t a = 1, b = 0;
    for (unsigned char c : raw) { a = (a + c) % 65521; b = (b + a) % 65521; }
    for (size_t pos = 0; pos < raw.size() || pos == 0;) {
        size_t len = std::min<size_t>(65535, raw.size() - pos);
        bool last = pos + len >= raw.size();
        z.push_back(last ? 1 : 0);
        z.push_back((unsigned char)(len & 0xFF)); z.push_back((unsigned char)(len >> 8));
        z.push_back((unsigned char)(~len & 0xFF)); z.push_back((unsigned char)((~len >> 8) & 0xFF));
        z.insert(z.end(), raw.begin() + pos, raw.begin() + pos + len);
        pos += len;
        if (last) break;
    }
    uint32_t adler = (b << 16) | a;
    for (int s = 24; s >= 0; s -= 8) z.push_back((unsigned char)(adler >> s));
    std::ofstream f(path, std::ios::binary);
    if (!f) return false;
    auto be32 = [&](uint32_t v) { unsigned char c[4] = {(unsigned char)(v >> 24), (unsigned char)(v >> 16), (unsigned char)(v >> 8), (unsigned char)v}; f.write((const char*)c, 4); };
    auto chunk = [&](const char* type, const std::vector<unsigned char>& data) {
        be32((uint32_t)data.size());
        std::vector<unsigned char> td(type, type + 4); td.insert(td.end(), data.begin(), data.end());
        f.write((const char*)td.data(), (std::streamsize)td.size());
        be32(crc32(td.data(), td.size()) ^ 0xFFFFFFFFu);
    };
    const unsigned char sig[8] = {137, 80, 78, 71, 13, 10, 26, 10};
    f.write((const char*)sig, 8);
    std::vector<unsigned char> ihdr = {(unsigned char)(w >> 24), (unsigned char)(w >> 16), (unsigned char)(w >> 8), (unsigned char)w,
                                       (unsigned char)(h >> 24), (unsigned char)(h >> 16), (unsigned char)(h >> 8), (unsigned char)h,
                                       8, 6, 0, 0, 0};
    chunk("IHDR", ihdr);
    chunk("IDAT", z);
    chunk("IEND", {});
    return (bool)f;
}

}  // namespace rt
