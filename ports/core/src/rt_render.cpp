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

// ---------------------------------------------------------------- ノイズ除去 (macOS 版 Denoiser.swift と同じ考え方)
// 画素ごとの「手がかり」: 最初に当たった面の法線・地の色・距離。これは 1 本の光線でノイズなく求まる
struct Features {
    std::vector<float> normal, albedo, depth;
};

static void computeFeatures(const World& w, int W, int H, int threads, Features& f) {
    f.normal.assign((size_t)W * H * 3, 0.f);
    f.albedo.assign((size_t)W * H * 3, 0.f);
    f.depth.assign((size_t)W * H, 1e30f);
    std::atomic<int> nextRow{0};
    auto work = [&]() {
        Rng rng(99);
        for (int y; (y = nextRow++) < H;) {
            for (int x = 0; x < W; ++x) {
                Ray r = w.camera.ray((x + 0.5) / W, 1 - (y + 0.5) / H, rng);
                size_t i = (size_t)y * W + x;
                Hit h;
                Vec3 a, n;
                if (w.hit(r, 1e-4, kInf, h)) {
                    n = h.n;
                    f.depth[i] = (float)h.t;
                    switch (h.mat->kind) {     // 鏡・ガラスは映り込みがそのまま絵なので、地の色は白で割らない
                    case Material::Kind::Metal: case Material::Kind::Glass: a = Vec3(1, 1, 1); break;
                    case Material::Kind::Emissive: a = Vec3(1, 1, 1); break;
                    default: a = h.mat->albedoAt(h);
                    }
                } else {
                    a = Vec3(1, 1, 1);
                }
                for (int k = 0; k < 3; ++k) { f.normal[3 * i + k] = (float)n[k]; f.albedo[3 * i + k] = (float)a[k]; }
            }
        }
    };
    std::vector<std::thread> pool;
    for (int t = 0; t < threads; ++t) pool.emplace_back(work);
    for (auto& t : pool) t.join();
}

/// À-Trous ウェーブレット・フィルタ: 間隔を 1,2,4,8,16 と広げながら 5×5 でぼかす。
/// 色・法線・距離・地の色が大きく違う隣とは混ぜないので、輪郭や模様は残る
static void denoiseImage(std::vector<float>& rgb, const std::vector<float>& var, const Features& f, int W, int H, int threads) {
    const size_t N = (size_t)W * H;
    // 地の色で割って「光の当たり方」だけをぼかす (模様をぼかさない)
    std::vector<float> c(N * 3), tmp(N * 3);
    for (size_t i = 0; i < N * 3; ++i) c[i] = rgb[i] / std::max(f.albedo[i], 0.02f);
    // ばらつきは 3×3 でならしてから使う (1 画素の見積もりは当てにならない)
    std::vector<float> v(N), vtmp(N);
    for (int y = 0; y < H; ++y)
        for (int x = 0; x < W; ++x) {
            float s = 0, n = 0;
            for (int dy = -1; dy <= 1; ++dy)
                for (int dx = -1; dx <= 1; ++dx) {
                    int xx = x + dx, yy = y + dy;
                    if (xx < 0 || yy < 0 || xx >= W || yy >= H) continue;
                    s += var[(size_t)yy * W + xx]; n += 1;
                }
            v[(size_t)y * W + x] = s / n;
        }
    static const float k5[5] = {1.f / 16, 1.f / 4, 3.f / 8, 1.f / 4, 1.f / 16};
    auto lum = [](const float* p) { return 0.2126f * p[0] + 0.7152f * p[1] + 0.0722f * p[2]; };
    for (int it = 0; it < 5; ++it) {
        const int step = 1 << it;
        std::atomic<int> nextRow{0};
        auto work = [&]() {
            for (int y; (y = nextRow++) < H;) {
                for (int x = 0; x < W; ++x) {
                    size_t i = (size_t)y * W + x;
                    const float* cp = &c[3 * i];
                    const float lp = lum(cp);
                    const float sigL = 4.0f * std::sqrt(std::max(v[i], 0.f)) + 0.02f * (lp + 0.02f) + 1e-3f;
                    const float* np = &f.normal[3 * i];
                    const float dp = f.depth[i];
                    const float* ap = &f.albedo[3 * i];
                    float sum[3] = {0, 0, 0}, wsum = 0, vsum = 0;
                    for (int dy = -2; dy <= 2; ++dy) {
                        int yy = y + dy * step;
                        if (yy < 0 || yy >= H) continue;
                        for (int dx = -2; dx <= 2; ++dx) {
                            int xx = x + dx * step;
                            if (xx < 0 || xx >= W) continue;
                            size_t j = (size_t)yy * W + xx;
                            const float* cq = &c[3 * j];
                            const float* nq = &f.normal[3 * j];
                            const float* aq = &f.albedo[3 * j];
                            float wn = std::max(0.f, np[0] * nq[0] + np[1] * nq[1] + np[2] * nq[2]);
                            wn *= wn; wn *= wn; wn *= wn; wn *= wn; wn *= wn;     // 32 乗 (向きが違う面とは混ぜない)
                            if (np[0] == 0 && np[1] == 0 && np[2] == 0 && nq[0] == 0 && nq[1] == 0 && nq[2] == 0) wn = 1;
                            float dz = std::fabs(dp - f.depth[j]) / (std::max(dp, 1e-3f) * 0.02f * step + 1e-4f);
                            float da = std::fabs(ap[0] - aq[0]) + std::fabs(ap[1] - aq[1]) + std::fabs(ap[2] - aq[2]);
                            float wl = std::fabs(lp - lum(cq)) / sigL;
                            float e = dz + wl + da * 4.f;
                            if (e > 12.f || wn < 1e-6f) continue;
                            float w = k5[dx + 2] * k5[dy + 2] * wn * std::exp(-e);
                            sum[0] += cq[0] * w; sum[1] += cq[1] * w; sum[2] += cq[2] * w;
                            wsum += w; vsum += w * w * v[j];
                        }
                    }
                    if (wsum > 1e-12f) {
                        for (int k = 0; k < 3; ++k) tmp[3 * i + k] = sum[k] / wsum;
                        vtmp[i] = vsum / (wsum * wsum);
                    } else {
                        for (int k = 0; k < 3; ++k) tmp[3 * i + k] = cp[k];
                        vtmp[i] = v[i];
                    }
                }
            }
        };
        std::vector<std::thread> pool;
        for (int t = 0; t < threads; ++t) pool.emplace_back(work);
        for (auto& t : pool) t.join();
        c.swap(tmp); v.swap(vtmp);
    }
    for (size_t i = 0; i < N * 3; ++i) rgb[i] = c[i] * std::max(f.albedo[i], 0.02f);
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
    const size_t NP = (size_t)W * H;
    std::vector<double> acc2(NP, 0.0);            // 明るさの 2 乗の和 (ばらつき = 誤差の見積もり)
    std::vector<int> count(NP, 0);                // 画素ごとのサンプル数 (適応サンプリングで変わる)
    std::vector<unsigned char> settled(NP, 0);    // 落ち着いた画素 (もう追加しない)
    Features feat;
    const bool doDenoise = req.denoise;
    if (doDenoise) computeFeatures(world, W, H, threads, feat);
    const int minAdaptive = std::max(16, spp / 8);

    // 途中経過・完成の画像 (ノイズ除去をかける)
    auto resolve = [&](Image& img) {
        std::vector<float> var(NP, 0.f);
        for (size_t p = 0; p < NP; ++p) {
            int n = std::max(count[p], 1);
            for (int k = 0; k < 3; ++k) img.rgb[3 * p + k] = (float)(acc[3 * p + k] / n);
            double m = (acc[3 * p] + acc[3 * p + 1] + acc[3 * p + 2]) / (3.0 * n);
            double v = std::max(0.0, acc2[p] / n - m * m);
            var[p] = (float)(v / n);                    // 平均の分散
        }
        if (doDenoise) denoiseImage(img.rgb, var, feat, W, H, threads);
    };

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
                        size_t p = (size_t)y * W + x;
                        if (settled[p]) continue;
                        Vec3 sum; double sum2 = 0;
                        for (int s = 0; s < n; ++s) {
                            double u = (x + rng.uniform()) / W, v = (y + rng.uniform()) / H;
                            Vec3 c = radiance(world, world.camera.ray(u, 1 - v, rng), rng);
                            if (!c.finite()) c = Vec3();
                            // まれに出るとても明るいサンプル (ホタル) を抑える
                            double mc = c.maxComp();
                            if (mc > 20.0) c = c * (20.0 / mc);
                            sum += c;
                            double l = (c.x + c.y + c.z) / 3;
                            sum2 += l * l;
                        }
                        acc[3 * p] += sum.x; acc[3 * p + 1] += sum.y; acc[3 * p + 2] += sum.z;
                        acc2[p] += sum2;
                        count[p] += n;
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
        // 適応サンプリング: 誤差 (平均の標準偏差) が明るさに比べて十分小さい画素は打ち切る
        if (req.adaptive && done >= minAdaptive && round + 1 < schedule.size()) {
            size_t nSettled = 0;
            for (size_t p = 0; p < NP; ++p) {
                if (settled[p]) { ++nSettled; continue; }
                int c = count[p];
                double m = (acc[3 * p] + acc[3 * p + 1] + acc[3 * p + 2]) / (3.0 * c);
                double v = std::max(0.0, acc2[p] / c - m * m);
                double err = std::sqrt(v / c);
                if (err < 0.012 * (m + 0.08)) { settled[p] = 1; ++nSettled; }
            }
            if (nSettled == NP) { done = spp; }
        }
        if (progress && done < spp) { resolve(out); progress((double)done / spp, &out); }
        if (done >= spp) break;
    }
    if (done > 0) resolve(out);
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
