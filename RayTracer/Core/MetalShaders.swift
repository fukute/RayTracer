// =====================================================================
// MetalShaders.swift  — GPU で動くパストレーシングのプログラム (Metal Shading Language)
// ---------------------------------------------------------------------
// 【学習ポイント】GPU の考え方
//   GPU は「同じ計算を、たくさんのデータに一斉に行う」のが得意です。
//   ここでは 1 つのスレッドが 1 画素を担当し、画素の数 (例: 50 万) だけ同時に動きます。
//   各スレッドは CPU 版の PathTracer.Li と同じ手順で光の経路をたどります:
//     1) カメラから光線を出す
//     2) BVH (境界箱の木) をたどって、最初に当たる三角形を探す
//     3) 当たった点で、光源からの直接光を足す (影の判定つき)
//     4) 材質に応じて次の方向 (拡散・反射・屈折) を選んで 2) に戻る
//   GPU では再帰呼び出しが使いにくいので、ループと「ここまでの減衰 (throughput)」で書きます。
//
// このファイルは文字列として持っておき、実行時に Metal でコンパイルします
// (Xcode のビルド設定を変えずに済み、コンパイルエラーもアプリのログに表示できる)。
// 構造体の並びは MetalPathTracer.swift の GPU〜 構造体と完全に一致させています (float4 のみ)。
// =====================================================================

enum MetalShaders {
    static let source = #"""
#include <metal_stdlib>
using namespace metal;

// ---------------- データの形 (Swift 側と同じ並び) ----------------
struct Node  { float4 a; float4 b; };                       // a.xyz = 箱の最小, a.w = 開始番号(int) / b.xyz = 最大, b.w = 個数(int)
struct Tri   { float4 v0; float4 e1; float4 e2; };           // v0.w = 材質番号(int)。e1, e2 = 辺 (v1-v0, v2-v0)
struct Shade { float4 n0; float4 n1; float4 n2; float4 uv01; float4 uv2; float4 tng; };
struct Mat   { float4 albedo; float4 emission; float4 p0; float4 p1; float4 p2;
               float4 tex; float4 mode; float4 colorB; float4 uvx; float4 uvr; };
//   p0 = (種類, 粗さ, 金属度, 屈折率)   p1 = (反射率, 透過, クリアコート, クリアコート粗さ)
//   p2 = (鏡面の強さ, 光沢の鋭さ, ぼかし fuzz, 切り抜きしきい値)
//   tex = (ベース, 金属粗さ, 法線, 発光) の画像番号 (-1 = なし)
//   mode = (色の種類 0単色 1市松 2格子 3画像, 間隔/拡大, 線の太さ, 透明モード 0不透明 1MASK 2BLEND)
//   uvx = (UV 拡大 u, v, ずらし u, v)   uvr = (回転, 上下反転, 法線の強さ, sRGB 変換)
struct Lgt   { float4 pos; float4 dir; float4 color; float4 spot; };
//   pos.w = 種類 (0 点, 1 平行, 2 スポット, 3 面, 4 環境光)   dir.xyz = (平行光源: 光源への向き / スポット: 照らす向き), dir.w = ぼかし半径
//   color.rgb = 色 × 強さ, color.w = 影を落とすか   spot = (cos 内角, cos 外角, 面光源の大きさ, -)
struct Uni   { float4 camOrigin; float4 camLowerLeft; float4 camHorizontal; float4 camVertical;
               float4 camU; float4 camV; float4 sky0; float4 skyTop; float4 skyBottom;
               float4 misc0; float4 misc1; };
//   sky0 = (空の種類 0既定 1単色 2グラデ 3手続き, 強さ, 間接光の倍率, フォグ濃さ)
//   misc0 = (幅, 高さ, 開始サンプル番号, 最大反射回数)   misc1 = (光源数, 乱数の種, 今回のサンプル数, 適応サンプリング)
//   camV.w = レンズ半径

constant float PI = 3.14159265358979;

// ---------------- 乱数 (PCG) ----------------
inline uint pcgNext(thread uint &s) {
    s = s * 747796405u + 2891336453u;
    uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}
inline float rnd(thread uint &s) { return float(pcgNext(s) >> 8) * (1.0 / 16777216.0); }
inline float3 randInSphere(thread uint &s) {
    for (int i = 0; i < 16; i++) {
        float3 p = float3(rnd(s), rnd(s), rnd(s)) * 2.0 - 1.0;
        if (dot(p, p) < 1.0) return p;
    }
    return float3(0.0, 0.0, 0.5);
}
inline float2 randInDisk(thread uint &s) {
    for (int i = 0; i < 16; i++) {
        float2 p = float2(rnd(s), rnd(s)) * 2.0 - 1.0;
        if (dot(p, p) < 1.0) return p;
    }
    return float2(0.0);
}
inline float3 safeNormalize(float3 v, float3 fallback) {
    float l = length(v);
    return l > 1e-12 ? v / l : fallback;
}

// ---------------- テクスチャ ----------------
constexpr sampler texSampler(address::repeat, filter::linear);

inline float3 srgbToLinear(float3 c) {
    return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= float3(0.04045));
}
inline float2 texUV(Mat m, float2 uv) {
    float2 st = uv * m.uvx.xy;
    float r = m.uvr.x;
    if (r != 0.0) { float c = cos(r), s = sin(r); st = float2(c * st.x + s * st.y, -s * st.x + c * st.y); }
    st += m.uvx.zw;
    if (m.uvr.y > 0.5) st.y = 1.0 - st.y;           // CPU の画像テクスチャは上下が逆
    return st;
}
inline float4 sampleLayer(texture2d_array<float> texs, float layer, float2 uv) {
    return texs.sample(texSampler, uv, uint(layer), level(0.0));
}

// 地の色 (透明度つき)。p = ワールド座標 (市松・格子模様用)
inline float4 baseColor(Mat m, float2 uv, float3 p, texture2d_array<float> texs) {
    float4 c = m.albedo;
    int mode = int(m.mode.x);
    if (mode == 1) {                                   // 市松模様 (CheckerTexture と同じ式)
        float s = m.mode.y / PI;
        int n = int(floor(p.x * s)) + int(floor(p.y * s)) + int(floor(p.z * s));
        c.rgb = ((n & 1) == 0) ? m.albedo.rgb : m.colorB.rgb;
    } else if (mode == 2) {                            // 格子線 (GridTexture と同じ式)
        float sp = m.mode.y, w = m.mode.z;
        float dx = fabs(p.x - round(p.x / sp) * sp), dz = fabs(p.z - round(p.z / sp) * sp);
        if (dx < w * 0.5 || dz < w * 0.5) {
            float f = 1.0 - clamp((length(p.xz) - 12.0) / 40.0, 0.0, 1.0);
            c.rgb = m.albedo.rgb + f * (m.colorB.rgb - m.albedo.rgb);
        }
    } else if (mode == 3 && m.tex.x >= 0.0) {          // 画像
        float4 s = sampleLayer(texs, m.tex.x, texUV(m, uv));
        if (m.uvr.w > 0.5) s.rgb = srgbToLinear(s.rgb);
        if (int(m.p0.x) == 6) c = c * s;               // glTF: 係数 × 画像
        else c = float4(s.rgb, s.a * c.a);
    }
    return c;
}

inline float2 metalRough(Mat m, float2 uv, texture2d_array<float> texs) {
    float metal = m.p0.z, rough = m.p0.y;
    if (m.tex.y >= 0.0) {
        float4 s = sampleLayer(texs, m.tex.y, texUV(m, uv));
        metal *= s.b; rough *= s.g;
    }
    return float2(metal, rough);
}

inline float3 emission(Mat m, float2 uv, texture2d_array<float> texs) {
    float3 e = m.emission.rgb;
    if (m.tex.w >= 0.0 && any(e > 0.0)) e *= srgbToLinear(sampleLayer(texs, m.tex.w, texUV(m, uv)).rgb);
    return e;
}

// ---------------- 光線と BVH ----------------
struct Hit { float t; int tri; float u; float v; };

inline float boxEnter(Node n, float3 o, float3 inv, float tmin, float tmax) {
    float3 t1 = (n.a.xyz - o) * inv;
    float3 t2 = (n.b.xyz - o) * inv;
    float3 mn = min(t1, t2), mx = max(t1, t2);
    float lo = max(max3(mn.x, mn.y, mn.z), tmin);
    float hi = min(min3(mx.x, mx.y, mx.z), tmax);
    return hi >= lo ? lo : INFINITY;
}

// 切り抜き (葉っぱ・窓など): この三角形のこの点を「無いもの」とみなすか
inline bool cutout(int k, float u, float v, device const Tri* tris, device const Shade* shade,
                   device const Mat* mats, texture2d_array<float> texs, thread uint &rng) {
    int mi = as_type<int>(tris[k].v0.w);
    Mat m = mats[mi];
    if (m.mode.w < 0.5) return false;
    Shade sh = shade[k];
    float w = 1.0 - u - v;
    float2 uv = w * sh.uv01.xy + u * sh.uv01.zw + v * sh.uv2.xy;
    float a = m.albedo.a;
    if (m.tex.x >= 0.0) a *= sampleLayer(texs, m.tex.x, texUV(m, uv)).a;
    if (m.mode.w < 1.5) return a < m.p2.w;        // MASK
    return rnd(rng) >= a;                         // BLEND: 透明度の確率ですり抜ける
}

// 最も近い交点を探す (anyHit = true なら、何かに当たった時点で終わる: 影の判定用)
inline Hit trace(float3 o, float3 d, float tmin, float tmax, bool anyHit,
                 device const Node* nodes, device const Tri* tris, device const Shade* shade,
                 device const Mat* mats, texture2d_array<float> texs, thread uint &rng) {
    Hit h; h.t = tmax; h.tri = -1; h.u = 0; h.v = 0;
    float3 inv = 1.0 / d;
    if (boxEnter(nodes[0], o, inv, tmin, tmax) == INFINITY) return h;
    int stack[64];
    int sp = 0;
    int ni = 0;
    while (true) {
        Node n = nodes[ni];
        int count = as_type<int>(n.b.w);
        int start = as_type<int>(n.a.w);
        if (count > 0) {
            for (int k = start; k < start + count; k++) {
                Tri tr = tris[k];
                float3 e1 = tr.e1.xyz, e2 = tr.e2.xyz;
                float3 p = cross(d, e2);
                float det = dot(e1, p);
                if (fabs(det) < 1e-20) continue;
                float invDet = 1.0 / det;
                float3 s = o - tr.v0.xyz;
                float u = dot(s, p) * invDet;
                if (u < 0.0 || u > 1.0) continue;
                float3 q = cross(s, e1);
                float v = dot(d, q) * invDet;
                if (v < 0.0 || u + v > 1.0) continue;
                float t = dot(e2, q) * invDet;
                if (t < tmin || t > h.t) continue;
                if (cutout(k, u, v, tris, shade, mats, texs, rng)) continue;
                h.t = t; h.tri = k; h.u = u; h.v = v;
                if (anyHit) return h;
            }
        } else {
            int nearI = ni + 1, farI = start;
            float tn = boxEnter(nodes[nearI], o, inv, tmin, h.t);
            float tf = boxEnter(nodes[farI], o, inv, tmin, h.t);
            if (tf < tn) { int ti = nearI; nearI = farI; farI = ti; float tt = tn; tn = tf; tf = tt; }
            if (tn != INFINITY) {
                if (tf != INFINITY && sp < 64) { stack[sp] = farI; sp++; }
                ni = nearI;
                continue;
            }
        }
        if (sp == 0) break;
        sp--;
        ni = stack[sp];
    }
    return h;
}

// ---------------- 空 (CPU 版の background と同じ) ----------------
inline float3 background(float3 d, constant Uni &U) {
    float3 dir = normalize(d);
    int type = int(U.sky0.x);
    float intensity = U.sky0.y;
    float t = 0.5 * (dir.y + 1.0);
    if (type == 1) return U.skyTop.rgb * intensity;
    if (type == 2) return ((1.0 - t) * U.skyBottom.rgb + t * U.skyTop.rgb) * intensity;
    if (type == 3) {
        float3 sunDir = normalize(float3(0.5, 0.9, 0.2));
        float sd = max(0.0, dot(dir, sunDir));
        float3 sun = float3(1.0, 0.95, 0.85) * (pow(sd, 256.0) * 20.0);
        float3 glow = float3(1.0, 0.8, 0.5) * (pow(sd, 8.0) * 0.5);
        float y = dir.y;
        float3 sky = y >= 0.0 ? (1.0 - y) * float3(0.6, 0.8, 1.0) + y * float3(0.15, 0.35, 0.75)
                              : (1.0 + y) * float3(0.6, 0.8, 1.0) + (-y) * float3(0.8, 0.75, 0.7);
        return (sky + sun + glow) * intensity;
    }
    return (1.0 - t) * float3(1.0) + t * float3(0.5, 0.7, 1.0);
}

// ---------------- 当たった点の情報 ----------------
struct Surf { float3 p; float3 n; float3 gn; float2 uv; bool front; int mat; };

inline Surf surface(Hit h, float3 o, float3 d, device const Tri* tris, device const Shade* shade,
                    device const Mat* mats, texture2d_array<float> texs) {
    Surf s;
    Tri tr = tris[h.tri];
    Shade sh = shade[h.tri];
    float w = 1.0 - h.u - h.v;
    s.p = o + d * h.t;
    float3 gn = safeNormalize(cross(tr.e1.xyz, tr.e2.xyz), float3(0, 1, 0));
    float3 n = safeNormalize(w * sh.n0.xyz + h.u * sh.n1.xyz + h.v * sh.n2.xyz, gn);
    s.uv = w * sh.uv01.xy + h.u * sh.uv01.zw + h.v * sh.uv2.xy;
    s.mat = as_type<int>(tr.v0.w);
    Mat m = mats[s.mat];
    // 法線マップ (接線・従接線・法線の座標系でテクスチャの向きに傾ける)
    if (m.tex.z >= 0.0 && length(sh.tng.xyz) > 1e-6) {
        float3 tn = sampleLayer(texs, m.tex.z, texUV(m, s.uv)).rgb * 2.0 - 1.0;
        tn.xy *= m.uvr.z;
        float3 T = normalize(sh.tng.xyz - n * dot(n, sh.tng.xyz));
        float3 B = cross(n, T) * sh.tng.w;
        n = safeNormalize(T * tn.x + B * tn.y + n * tn.z, n);
    }
    s.front = dot(d, gn) < 0.0;
    float3 nn = dot(n, gn) < 0.0 ? -n : n;
    s.n = s.front ? nn : -nn;
    s.gn = s.front ? gn : -gn;
    return s;
}

// ---------------- 材質ごとの直接光の反射 (CPU 版の directLighting と同じ式) ----------------
inline float3 brdfDirect(Mat m, Surf s, float3 L, float3 V, float3 albedo, float2 mr, texture2d_array<float> texs) {
    float nDotL = max(0.0, dot(s.n, L));
    int type = int(m.p0.x);
    if (type == 6 || type == 5) {                      // glTF / PBR: Cook-Torrance
        float metal = mr.x, rough = max(0.05, mr.y);
        float nDotV = max(0.001, dot(s.n, V));
        float3 H = normalize(L + V);
        float nDotH = max(0.0, dot(s.n, H)), vDotH = max(0.0, dot(V, H));
        float a2 = (type == 6) ? pow(rough, 4.0) : rough * rough;
        float dd = nDotH * nDotH * (a2 - 1.0) + 1.0;
        float D = a2 / (PI * dd * dd + 1e-7);
        float k = (rough + 1.0) * (rough + 1.0) / 8.0;
        float G = (nDotV / (nDotV * (1.0 - k) + k)) * (max(nDotL, 0.001) / (max(nDotL, 0.001) * (1.0 - k) + k));
        float3 f0 = (type == 6) ? mix(float3(0.04), albedo, metal) : (metal > 0.5 ? albedo : float3(0.04));
        float3 F = f0 + (1.0 - f0) * pow(1.0 - vDotH, 5.0);
        float3 spec = F * (D * G / (4.0 * nDotV * max(nDotL, 0.001) + 1e-7));
        if (type == 6) {
            float3 kd = (1.0 - F) * ((1.0 - metal) * (1.0 - m.p1.y));
            return (kd * albedo + spec) * nDotL;
        }
        float3 kd = (1.0 - F) * (1.0 - metal);
        return (kd * albedo / PI + spec) * nDotL;
    }
    if (type == 1) {                                   // Phong
        float3 r = reflect(-L, s.n);
        float sp = pow(max(0.0, dot(r, V)), m.p2.y);
        return albedo * nDotL + float3(m.p2.x) * sp;
    }
    if (type == 2) return albedo * nDotL * (0.3 * m.p2.z);   // 金属 (完全な鏡は拡散なし)
    return albedo * nDotL;                             // Lambert など
}

inline float3 directLight(Mat m, Surf s, float3 V, float3 albedo, float2 mr, int lightCount,
                          device const Lgt* lights, device const Node* nodes, device const Tri* tris,
                          device const Shade* shade, device const Mat* mats, texture2d_array<float> texs,
                          thread uint &rng) {
    float3 sum = float3(0.0);
    float eps = max(1e-4, length(s.p) * 2e-6);
    float3 o = s.p + s.gn * eps;
    for (int i = 0; i < lightCount; i++) {
        Lgt l = lights[i];
        int type = int(l.pos.w);
        if (type == 4) { sum += l.color.rgb * albedo; continue; }      // 環境光
        float3 L; float dist; float3 col = l.color.rgb;
        if (type == 1) {                                               // 平行光源 (太陽): 向きを少しぼかすと柔らかい影
            L = normalize(l.dir.xyz + l.dir.w * randInSphere(rng));
            dist = INFINITY;
        } else if (type == 3) {                                        // 面光源 (下向きの四角)
            float sz = l.spot.z;
            float3 lp = l.pos.xyz + float3((rnd(rng) * 2.0 - 1.0) * sz, 0.0, (rnd(rng) * 2.0 - 1.0) * sz);
            float3 tl = lp - s.p; dist = length(tl); L = tl / dist;
            col *= max(0.0, dot(float3(0, -1, 0), -L)) / (dist * dist + 1e-6);
        } else {                                                       // 点光源・スポット
            float3 lp = l.pos.xyz + l.dir.w * randInSphere(rng);
            float3 tl = lp - s.p; dist = length(tl); L = tl / dist;
            col /= (dist * dist + 1e-6);
            if (type == 2) {
                float c = dot(-L, normalize(l.dir.xyz));
                if (c <= l.spot.y) continue;
                col *= min((c - l.spot.y) / max(l.spot.x - l.spot.y, 1e-5), 1.0);
            }
        }
        if (dot(s.n, L) <= 0.0) continue;
        if (l.color.w > 0.5) {
            Hit sh = trace(o, L, 1e-4, dist == INFINITY ? 1e30 : dist - eps * 2.0, true, nodes, tris, shade, mats, texs, rng);
            if (sh.tri >= 0) continue;                                 // 影
        }
        sum += brdfDirect(m, s, L, V, albedo, mr, texs) * col;
    }
    return sum;
}

// 理想の反射方向を粗さでぼかす (面の裏に潜らないように)
inline float3 glossy(float3 ideal, float3 n, float rough, thread uint &rng) {
    if (rough <= 0.001) return normalize(ideal);
    float r2 = rough * rough;
    for (int i = 0; i < 4; i++) {
        float3 d = normalize(normalize(ideal) + r2 * randInSphere(rng));
        if (dot(d, n) > 0.0) return d;
    }
    return normalize(ideal);
}

inline float3 diffuseDir(float3 n, thread uint &rng) {
    return safeNormalize(n + safeNormalize(randInSphere(rng), n), n);
}

// ---------------- 1 本の光の経路 (CPU 版の Li をループにしたもの) ----------------
inline float3 radiance(float3 o, float3 d, constant Uni &U, device const Node* nodes, device const Tri* tris,
                       device const Shade* shade, device const Mat* mats, device const Lgt* lights,
                       texture2d_array<float> texs, thread uint &rng) {
    float3 L = float3(0.0), thr = float3(1.0);
    int maxDepth = int(U.misc0.w);
    int lightCount = int(U.misc1.x);
    float fogD = U.sky0.w;
    for (int depth = 0; depth < maxDepth; depth++) {
        Hit h = trace(o, d, 1e-4, 1e30, false, nodes, tris, shade, mats, texs, rng);
        if (h.tri < 0) {
            float s = depth > 0 ? U.sky0.z : 1.0;                   // 跳ね返った光が見る空は「環境光」として弱める
            L += thr * s * background(d, U);
            break;
        }
        Surf s = surface(h, o, d, tris, shade, mats, texs);
        // 距離フォグ: 遠いほど背景色に溶ける
        if (fogD > 0.0) {
            float f = 1.0 - exp(-fogD * h.t);
            L += thr * f * background(d, U);
            thr *= (1.0 - f);
        }
        Mat m = mats[s.mat];
        int type = int(m.p0.x);
        float2 uv = s.uv;
        float4 bc = baseColor(m, uv, s.p, texs);
        float3 albedo = bc.rgb;
        float2 mr = metalRough(m, uv, texs);
        L += thr * emission(m, uv, texs);
        if (type == 4) break;                                         // 発光体: ここで終わり
        float3 V = -d;
        L += thr * directLight(m, s, V, type == 4 ? float3(0.0) : albedo, mr, lightCount, lights, nodes, tris, shade, mats, texs, rng);

        // ---- 次の方向を選ぶ ----
        float cosI = clamp(dot(-d, s.n), 0.0, 1.0);
        float sch5 = pow(1.0 - cosI, 5.0);
        float3 att = albedo;
        float3 nd;
        bool absorbed = false;
        bool transmitted = false;
        if (type == 1) {                                              // Phong: フレネル反射 or 拡散
            float r = m.p1.x;
            if (r > 0.0 && rnd(rng) < r + (1.0 - r) * sch5) { nd = reflect(d, s.n); att = float3(1.0); }
            else nd = diffuseDir(s.n, rng);
        } else if (type == 2) {                                       // 金属
            nd = normalize(reflect(d, s.n) + m.p2.z * randInSphere(rng));
            if (dot(nd, s.n) <= 0.0) absorbed = true;
            att = albedo * m.p1.x;
        } else if (type == 3) {                                       // ガラス
            float ior = m.p0.w;
            float eta = s.front ? 1.0 / ior : ior;
            float sinT = sqrt(max(0.0, 1.0 - cosI * cosI));
            float r0 = (1.0 - eta) / (1.0 + eta); r0 *= r0;
            float refl = r0 + (1.0 - r0) * sch5;
            if (eta * sinT > 1.0 || rnd(rng) < refl) nd = reflect(d, s.n);
            else { nd = refract(d, s.n, eta); transmitted = true; }
            att = albedo;
        } else if (type == 5) {                                       // PBR (CPU 版の PBRMaterial)
            if (mr.x > 0.5) {
                nd = normalize(reflect(d, s.n) + mr.y * randInSphere(rng));
                if (dot(nd, s.n) <= 0.0) absorbed = true;
            } else nd = diffuseDir(s.n, rng);
        } else if (type == 6) {                                       // glTF の PBR 材質
            float metal = mr.x, rough = mr.y;
            float tr = m.p1.y * (1.0 - metal);
            if (m.p1.z > 0.0 && rnd(rng) < m.p1.z * (0.04 + 0.96 * sch5)) {
                nd = glossy(reflect(d, s.n), s.n, m.p1.w, rng); att = float3(1.0);
            } else if (tr > 0.0 && rnd(rng) < tr) {
                float ior = m.p0.w;
                float eta = s.front ? 1.0 / ior : ior;
                float sinT2 = eta * eta * (1.0 - cosI * cosI);
                float r0 = (1.0 - ior) / (1.0 + ior); r0 *= r0;
                if (sinT2 > 1.0 || rnd(rng) < r0 + (1.0 - r0) * sch5) { nd = reflect(d, s.n); att = float3(1.0); }
                else { nd = glossy(refract(d, s.n, eta), -s.n, rough * 0.3, rng); transmitted = true; att = albedo; }
            } else {
                float3 f0 = mix(float3(0.04), albedo, metal);
                float3 fr = f0 + (1.0 - f0) * sch5;
                float pSpec = clamp(metal + (1.0 - metal) * (fr.x + fr.y + fr.z) / 3.0, 0.02, 0.98);
                if (rnd(rng) < pSpec) { nd = glossy(reflect(d, s.n), s.n, rough, rng); att = mix(float3(1.0), albedo, metal); }
                else nd = diffuseDir(s.n, rng);
            }
        } else {                                                      // Lambert
            nd = diffuseDir(s.n, rng);
        }
        if (absorbed) break;
        // ロシアンルーレット: 暗くなった経路は確率で打ち切り、生き残った分を明るくする (偏りなし)
        if (depth >= 3) {
            float surv = min(max3(att.x, att.y, att.z), 0.95);
            if (rnd(rng) > surv) break;
            att /= surv;
        }
        thr *= att;
        float eps = max(1e-4, length(s.p) * 2e-6);
        o = s.p + (transmitted ? -s.gn : (dot(nd, s.gn) >= 0.0 ? s.gn : -s.gn)) * eps;
        d = normalize(nd);
    }
    return L;
}

inline float3 cameraRay(float2 st, constant Uni &U, thread uint &rng, thread float3 &origin) {
    float2 rd = U.camV.w * randInDisk(rng);
    float3 offset = U.camU.xyz * rd.x + U.camV.xyz * rd.y;
    origin = U.camOrigin.xyz + offset;
    return normalize(U.camLowerLeft.xyz + st.x * U.camHorizontal.xyz + st.y * U.camVertical.xyz - U.camOrigin.xyz - offset);
}

// ---------------- 本体: 1 スレッド = 1 画素 ----------------
kernel void pathTrace(device const Node*  nodes  [[buffer(0)]],
                      device const Tri*   tris   [[buffer(1)]],
                      device const Shade* shade  [[buffer(2)]],
                      device const Mat*   mats   [[buffer(3)]],
                      device const Lgt*   lights [[buffer(4)]],
                      constant Uni&       U      [[buffer(5)]],
                      device float4*      accum  [[buffer(6)]],
                      device float4*      stats  [[buffer(7)]],
                      device const uint*  active [[buffer(8)]],
                      texture2d_array<float> texs [[texture(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    uint W = uint(U.misc0.x), H = uint(U.misc0.y);
    if (gid.x >= W || gid.y >= H) return;
    uint idx = gid.y * W + gid.x;
    if (U.misc1.w > 0.5 && active[idx] == 0u) return;               // 適応サンプリング: 収束済み
    uint first = uint(U.misc0.z);
    int n = int(U.misc1.z);
    uint rng = (idx * 9781u + first * 6271u) ^ (uint(U.misc1.y) * 26699u);
    pcgNext(rng); pcgNext(rng);
    float3 sum = float3(0.0);
    float ls = 0.0, lq = 0.0;
    for (int k = 0; k < n; k++) {
        float2 st = float2((float(gid.x) + rnd(rng)) / float(W), 1.0 - (float(gid.y) + rnd(rng)) / float(H));
        float3 o;
        float3 d = cameraRay(st, U, rng, o);
        float3 c = radiance(o, d, U, nodes, tris, shade, mats, lights, texs, rng);
        if (!all(isfinite(c))) c = float3(0.0);
        sum += c;
        float l = dot(c, float3(0.2126, 0.7152, 0.0722));
        ls += l; lq += l * l;
    }
    accum[idx] += float4(sum, float(n));
    stats[idx] += float4(ls, lq, 0.0, 0.0);
}

// ---------------- ノイズ除去用の補助情報 (地の色・法線・距離) ----------------
kernel void auxPass(device const Node*  nodes  [[buffer(0)]],
                    device const Tri*   tris   [[buffer(1)]],
                    device const Shade* shade  [[buffer(2)]],
                    device const Mat*   mats   [[buffer(3)]],
                    constant Uni&       U      [[buffer(5)]],
                    device float4*      albedoOut [[buffer(6)]],
                    device float4*      normalOut [[buffer(7)]],
                    texture2d_array<float> texs [[texture(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    uint W = uint(U.misc0.x), H = uint(U.misc0.y);
    if (gid.x >= W || gid.y >= H) return;
    uint idx = gid.y * W + gid.x;
    uint rng = idx * 7919u + 17u;
    float2 st = float2((float(gid.x) + 0.5) / float(W), 1.0 - (float(gid.y) + 0.5) / float(H));
    float3 o = U.camOrigin.xyz;
    float3 d = normalize(U.camLowerLeft.xyz + st.x * U.camHorizontal.xyz + st.y * U.camVertical.xyz - o);
    float3 tint = float3(1.0);
    float dist = 0.0;
    albedoOut[idx] = float4(1.0, 1.0, 1.0, 0.0);
    normalOut[idx] = float4(0.0, 0.0, 0.0, INFINITY);
    for (int i = 0; i < 4; i++) {
        Hit h = trace(o, d, 1e-4, 1e30, false, nodes, tris, shade, mats, texs, rng);
        if (h.tri < 0) return;
        Surf s = surface(h, o, d, tris, shade, mats, texs);
        dist += h.t;
        Mat m = mats[s.mat];
        int type = int(m.p0.x);
        float2 mr = metalRough(m, s.uv, texs);
        float4 bc = baseColor(m, s.uv, s.p, texs);
        float eps = max(1e-4, length(s.p) * 2e-6);
        // 鏡・ガラスは、その先に映る物を補助情報にする
        bool mirror = (type == 2 && m.p2.z < 0.15) || (type == 6 && mr.x > 0.8 && mr.y < 0.15);
        bool glass = (type == 3) || (type == 6 && m.p1.y > 0.5);
        if (mirror) { tint *= bc.rgb; d = reflect(d, s.n); o = s.p + s.gn * eps; continue; }
        if (glass) {
            float ior = m.p0.w; float eta = s.front ? 1.0 / ior : ior;
            float3 r = refract(d, s.n, eta);
            if (length(r) < 1e-6) { d = reflect(d, s.n); o = s.p + s.gn * eps; }
            else { d = normalize(r); o = s.p - s.gn * eps; }
            if (type == 3) tint *= bc.rgb;
            continue;
        }
        float3 a = (type == 4) ? float3(1.0) : bc.rgb;
        albedoOut[idx] = float4(tint * a, 0.0);
        normalOut[idx] = float4(s.n, dist);
        return;
    }
}
"""#
}
