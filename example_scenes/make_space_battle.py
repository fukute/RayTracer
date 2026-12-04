#!/usr/bin/env python3
# =====================================================================
# make_space_battle.py — 宇宙戦闘シーンのサンプルを作る
# ---------------------------------------------------------------------
#   python3 make_space_battle.py            → space_battle/ に GLB 5 つと space_battle.json
#   python3 make_space_battle.py --swift F   → アプリ内生成用の Swift ファイル (船の設計図) も書く
#
# アプリの「宇宙戦闘シーンを生成」(Core/SpaceBattle.swift) と同じ手順・同じ乱数で作ります。
#   守備側: 要塞星 (球 + 輪 + 尖塔)・ハンマーヘッド型の母艦 3 隻・デルタ翼の戦闘機 24 機 (濃い灰色 + 赤い光)
#   攻撃側: 円筒 + リングの巡洋艦 3 隻・前進翼の戦闘機 16 機 (白 + 橙 + 水色の光)
#   光弾・爆発・星空・カメラ (遠景 → 攻撃機の後ろから → 守備機の横から → 巡洋艦の回り込み) のカット割り
# デザインはこのサンプルのためのオリジナルです。
# =====================================================================
import json, math, os, struct, sys

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "space_battle")

# ---------------------------------------------------------------------
# 船の設計図: 部品 = 単位形状 (球 r=1 / 箱 半サイズ 1 / 円柱・円錐 r=1 h=2 (Y 軸) / トーラス R=1 管 t)
#   p = 位置, r = 回転 [度] (R = Ry·Rx·Rz), s = 拡大, m = 材質番号
# ---------------------------------------------------------------------
def mat(name, color, metallic, rough, emissive=None, strength=1.0):
    d = {"name": name, "color": color, "metallic": metallic, "roughness": rough}
    if emissive: d["emissive"] = emissive; d["strength"] = strength
    return d

DEF_MATS = [mat("d_hull", [0.11, 0.11, 0.13], 0.6, 0.42), mat("d_trim", [0.32, 0.04, 0.04], 0.3, 0.5),
            mat("d_glow", [0.0, 0.0, 0.0], 0.0, 1.0, [1.0, 0.15, 0.08], 8.0), mat("d_glass", [0.02, 0.02, 0.03], 0.0, 0.08)]
ATT_MATS = [mat("a_hull", [0.72, 0.70, 0.64], 0.2, 0.5), mat("a_trim", [0.75, 0.32, 0.04], 0.2, 0.45),
            mat("a_glow", [0.0, 0.0, 0.0], 0.0, 1.0, [0.2, 0.65, 1.0], 8.0), mat("a_glass", [0.05, 0.10, 0.16], 0.0, 0.08)]

def part(k, m, p, s, r=(0, 0, 0), t=None):
    d = {"k": k, "m": m, "p": [round(x, 4) for x in p], "s": [round(x, 4) for x in s], "r": [round(x, 3) for x in r]}
    if t is not None: d["t"] = t
    return d

def aim_euler(d):
    """Y 軸を方向 d に向ける回転 (R = Ry·Rx·Rz の度)"""
    x, y, z = d; n = math.sqrt(x * x + y * y + z * z); x, y, z = x / n, y / n, z / n
    a = math.degrees(math.acos(max(-1, min(1, y))))
    b = math.degrees(math.atan2(x, z)) if a > 1e-6 else 0.0
    return (a, b, 0.0)

def ships():
    S = {}
    # --- 守備側 戦闘機: デルタ翼 ---
    P = [part("cone", 0, (0, 0, 0.3), (0.35, 1.2, 0.35), (90, 0, 0)),
         part("cyl", 0, (0, 0, -1.0), (0.38, 0.35, 0.38), (90, 0, 0)),
         part("cyl", 2, (0, 0, -1.4), (0.25, 0.05, 0.25), (90, 0, 0)),
         part("sphere", 3, (0, 0.24, 0.05), (0.18, 0.14, 0.42))]
    for sx in (1, -1):
        P += [part("box", 0, (0.95 * sx, 0, -0.7), (0.75, 0.05, 0.45), (0, 28 * sx, 0)),
              part("box", 1, (1.62 * sx, 0.22, -1.0), (0.04, 0.3, 0.28)),
              part("box", 2, (1.62 * sx, 0.0, -1.3), (0.05, 0.05, 0.03))]
    S["d_fighter"] = {"materials": DEF_MATS, "parts": P}
    # --- 守備側 母艦: ハンマーヘッド型 ---
    P = [part("box", 0, (0, 0, 0), (1.6, 0.7, 8)),
         part("box", 1, (0, 0, 8.5), (3.2, 0.35, 0.8)),
         part("box", 0, (0, 1.25, -4), (0.7, 0.6, 1.2)),
         part("box", 2, (0, 1.45, -2.78), (0.55, 0.1, 0.05)),
         part("box", 1, (0, 0.9, 2), (0.08, 0.4, 3))]
    for sx in (1, -1):
        P += [part("box", 0, (2.4 * sx, -0.2, 1), (0.7, 0.5, 4)),
              part("box", 2, (2.4 * sx, -0.2, 5.02), (0.5, 0.15, 0.05))]
    for x in (-1, 0, 1):
        P += [part("cyl", 0, (x, 0, -8.3), (0.45, 0.3, 0.45), (90, 0, 0)),
              part("cyl", 2, (x, 0, -8.62), (0.36, 0.03, 0.36), (90, 0, 0))]
    S["d_carrier"] = {"materials": DEF_MATS, "parts": P}
    # --- 守備側 要塞星: 球 + 赤く光る帯 + 傾いた 2 本の輪 + 赤道の尖塔 + 表面の区画 ---
    P = [part("sphere", 0, (0, 0, 0), (12, 12, 12)),
         part("torus", 2, (0, 0, 0), (12.02, 12.02, 12.02), t=0.025),
         part("torus", 1, (0, 0, 0), (17, 17, 17), (25, 0, 0), t=0.02),
         part("torus", 0, (0, 0, 0), (19.5, 19.5, 19.5), (-22, 60, 0), t=0.012)]
    for k in range(8):
        a = 2 * math.pi * k / 8
        d = (math.cos(a), 0.0, math.sin(a))
        P.append(part("cone", 1, tuple(11.6 * c + 1.8 * c for c in d), (0.9, 2.2, 0.9), aim_euler(d)))
        P.append(part("sphere", 2, tuple(15.8 * c for c in d), (0.35, 0.35, 0.35)))
    for sy in (1, -1):
        P += [part("cyl", 0, (0, 12.6 * sy, 0), (1.4, 1.2, 1.4)),
              part("sphere", 2, (0, 13.9 * sy, 0), (0.6, 0.6, 0.6))]
    n = 0
    for lat in (-50, -30, 30, 50):
        for j in range(6):
            lon = 2 * math.pi * (j + (0.5 if lat > 0 else 0)) / 6 + n * 0.1
            la = math.radians(lat)
            d = (math.cos(la) * math.cos(lon), math.sin(la), math.cos(la) * math.sin(lon))
            P.append(part("box", 1 if (j + n) % 2 else 3, tuple(11.85 * c for c in d), (1.6, 0.35, 0.9), aim_euler(d)))
        n += 1
    S["d_fortress"] = {"materials": DEF_MATS, "parts": P}
    # --- 攻撃側 戦闘機: 前進翼 + 翼端ポッド ---
    P = [part("cyl", 0, (0, 0, 0), (0.22, 1.0, 0.22), (90, 0, 0)),
         part("cone", 1, (0, 0, 1.25), (0.22, 0.25, 0.22), (90, 0, 0)),
         part("sphere", 3, (0, 0.18, 0.45), (0.16, 0.12, 0.35)),
         part("box", 1, (0, 0.4, -0.75), (0.03, 0.35, 0.3)),
         part("cyl", 2, (0, 0, -1.02), (0.17, 0.03, 0.17), (90, 0, 0))]
    for sx in (1, -1):
        P += [part("box", 0, (0.8 * sx, 0, -0.1), (0.7, 0.04, 0.3), (0, -20 * sx, 0)),
              part("box", 1, (0.8 * sx, 0.045, -0.1), (0.6, 0.01, 0.06), (0, -20 * sx, 0)),
              part("cyl", 0, (1.45 * sx, 0, -0.05), (0.12, 0.45, 0.12), (90, 0, 0)),
              part("cyl", 2, (1.45 * sx, 0, -0.52), (0.09, 0.03, 0.09), (90, 0, 0))]
    S["a_fighter"] = {"materials": ATT_MATS, "parts": P}
    # --- 攻撃側 巡洋艦: 円筒の船体 + 大きなリング ---
    P = [part("cyl", 0, (0, 0, 0), (1.6, 6, 1.6), (90, 0, 0)),
         part("sphere", 0, (0, 0, 6), (1.6, 1.6, 2.6)),
         part("torus", 1, (0, 0, 1), (3.2, 3.2, 3.2), (90, 0, 0), t=0.08),
         part("torus", 2, (0, 0, 4.6), (1.62, 1.62, 1.62), (90, 0, 0), t=0.02),
         part("box", 0, (0, 2.2, 1), (0.15, 1.0, 0.15)), part("box", 0, (0, -2.2, 1), (0.15, 1.0, 0.15)),
         part("box", 0, (2.2, 0, 1), (1.0, 0.15, 0.15)), part("box", 0, (-2.2, 0, 1), (1.0, 0.15, 0.15)),
         part("box", 0, (0, 1.9, -2), (0.5, 0.5, 1.5)),
         part("box", 3, (0, 2.2, -0.52), (0.4, 0.12, 0.03)),
         part("cyl", 0, (0, 0, -6.5), (2.0, 0.6, 2.0), (90, 0, 0)),
         part("cyl", 2, (0, 0, -7.12), (1.6, 0.03, 1.6), (90, 0, 0))]
    for sx in (1, -1):
        P += [part("cyl", 0, (2.4 * sx, 0, -4.5), (0.6, 1.6, 0.6), (90, 0, 0)),
              part("cyl", 2, (2.4 * sx, 0, -6.12), (0.45, 0.03, 0.45), (90, 0, 0))]
    S["a_cruiser"] = {"materials": ATT_MATS, "parts": P}
    return S

# ---------------------------------------------------------------------
# 単位形状の三角形 (アプリの Tessellator と同じ作り方)
# ---------------------------------------------------------------------
def grid(nu, nv, f):
    P, N, I = [], [], []
    for j in range(nv + 1):
        for i in range(nu + 1):
            p, n = f(i / nu, j / nv); P.append(p); N.append(n)
    for j in range(nv):
        for i in range(nu):
            a = j * (nu + 1) + i; b = a + 1; c = a + nu + 1; d = c + 1
            I += [a, c, b, b, c, d]
    return P, N, I

def fix_winding(P, N, I):
    out = []
    for k in range(0, len(I), 3):
        a, b, c = I[k:k + 3]
        e1 = [P[b][q] - P[a][q] for q in range(3)]; e2 = [P[c][q] - P[a][q] for q in range(3)]
        cr = [e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0]]
        nn = [N[a][q] + N[b][q] + N[c][q] for q in range(3)]
        out += [a, b, c] if sum(cr[q] * nn[q] for q in range(3)) >= 0 else [a, c, b]
    return out

def unit_shape(k, t=0.25, d=12):
    tau = 2 * math.pi
    meshes = []
    if k == "sphere":
        meshes.append(grid(d * 2, d, lambda s, v: (lambda n: (n, n))(
            (math.sin(v * math.pi) * math.cos(s * tau), math.cos(v * math.pi), math.sin(v * math.pi) * math.sin(s * tau)))))
    elif k == "box":
        for a in range(3):
            for sg in (1, -1):
                def f(x, y, a=a, sg=sg):
                    p = [0, 0, 0]; p[a] = sg; p[(a + 1) % 3] = (x - .5) * 2; p[(a + 2) % 3] = (y - .5) * 2
                    n = [0, 0, 0]; n[a] = sg
                    return tuple(p), tuple(n)
                meshes.append(grid(1, 1, f))
    elif k == "cyl":
        meshes.append(grid(d * 2, 1, lambda s, v: ((math.cos(s * tau), (v - .5) * 2, math.sin(s * tau)),
                                                   (math.cos(s * tau), 0, math.sin(s * tau)))))
        for sg in (1, -1):
            meshes.append(grid(d * 2, 1, lambda s, v, sg=sg: ((v * math.cos(s * tau), sg, v * math.sin(s * tau)), (0, sg, 0))))
    elif k == "cone":
        def f(s, v):
            th = s * tau; n = (math.cos(th) * 2, 1.0, math.sin(th) * 2); l = math.sqrt(sum(c * c for c in n))
            return ((1 - v) * math.cos(th), -1 + 2 * v, (1 - v) * math.sin(th)), tuple(c / l for c in n)
        meshes.append(grid(d * 2, max(1, d // 4), f))
        meshes.append(grid(d * 2, 1, lambda s, v: ((v * math.cos(s * tau), -1, v * math.sin(s * tau)), (0, -1, 0))))
    elif k == "torus":
        def f(s, v):
            th, ph = s * tau, v * tau
            n = (math.cos(ph) * math.cos(th), math.sin(ph), math.cos(ph) * math.sin(th))
            return (math.cos(th) + n[0] * t, n[1] * t, math.sin(th) + n[2] * t), n
        meshes.append(grid(d * 4, d, f))
    P, N, I = [], [], []
    for (p, n, i) in meshes:
        base = len(P); P += p; N += n; I += [x + base for x in fix_winding(p, n, i)]
    return P, N, I

def rot(e):
    a, b, c = (math.radians(x) for x in e)
    def mm(A, B): return [[sum(A[i][k] * B[k][j] for k in range(3)) for j in range(3)] for i in range(3)]
    Rx = [[1, 0, 0], [0, math.cos(a), -math.sin(a)], [0, math.sin(a), math.cos(a)]]
    Ry = [[math.cos(b), 0, math.sin(b)], [0, 1, 0], [-math.sin(b), 0, math.cos(b)]]
    Rz = [[math.cos(c), -math.sin(c), 0], [math.sin(c), math.cos(c), 0], [0, 0, 1]]
    return mm(mm(Ry, Rx), Rz)

def build_ship(spec):
    per = {}
    for p in spec["parts"]:
        P, N, I = unit_shape(p["k"], p.get("t", 0.25), 10 if p["k"] != "sphere" or p["s"][0] < 5 else 32)
        R = rot(p["r"]); s = p["s"]; c = p["p"]
        TP = []; TN = []
        for (x, y, z), (nx, ny, nz) in zip(P, N):
            v = (x * s[0], y * s[1], z * s[2])
            TP.append(tuple(sum(R[i][k] * v[k] for k in range(3)) + c[i] for i in range(3)))
            w = (nx / s[0], ny / s[1], nz / s[2])
            q = [sum(R[i][k] * w[k] for k in range(3)) for i in range(3)]
            l = math.sqrt(sum(x * x for x in q)) or 1
            TN.append(tuple(x / l for x in q))
        P0, N0, I0 = per.setdefault(p["m"], ([], [], []))
        base = len(P0); P0 += TP; N0 += TN; I0 += [i + base for i in I]
    return per

def write_glb(path, name, spec):
    per = build_ship(spec)
    bin_ = bytearray(); bvs = []; accs = []; meshes = []; nodes = [{"name": name, "children": []}]
    def add(data, fmt, count, typ, target, mm=None, comp=5126):
        while len(bin_) % 4: bin_.append(0)
        off = len(bin_); bin_.extend(struct.pack("<%d%s" % (len(data), fmt), *data))
        bvs.append({"buffer": 0, "byteOffset": off, "byteLength": len(data) * 4, "target": target})
        a = {"bufferView": len(bvs) - 1, "componentType": comp, "count": count, "type": typ}
        if mm: a["min"], a["max"] = mm
        accs.append(a); return len(accs) - 1
    for m, (P, N, I) in sorted(per.items()):
        lo = [min(p[i] for p in P) for i in range(3)]; hi = [max(p[i] for p in P) for i in range(3)]
        pa = add([c for p in P for c in p], "f", len(P), "VEC3", 34962, (lo, hi))
        na = add([c for n in N for c in n], "f", len(N), "VEC3", 34962)
        ia = add(I, "I", len(I), "SCALAR", 34963, comp=5125)
        meshes.append({"name": spec["materials"][m]["name"], "primitives": [{"attributes": {"POSITION": pa, "NORMAL": na}, "indices": ia, "material": m, "mode": 4}]})
        nodes[0]["children"].append(len(nodes)); nodes.append({"name": spec["materials"][m]["name"], "mesh": len(meshes) - 1})
    mats = []; ext_used = set()
    for m in spec["materials"]:
        d = {"name": m["name"], "pbrMetallicRoughness": {"baseColorFactor": m["color"] + [1.0],
             "metallicFactor": m["metallic"], "roughnessFactor": m["roughness"]}}
        if "emissive" in m:
            d["emissiveFactor"] = m["emissive"]
            d["extensions"] = {"KHR_materials_emissive_strength": {"emissiveStrength": m["strength"]}}
            ext_used.add("KHR_materials_emissive_strength")
        mats.append(d)
    g = {"asset": {"version": "2.0", "generator": "RayTracer make_space_battle.py"}, "scene": 0,
         "scenes": [{"nodes": [0]}], "nodes": nodes, "meshes": meshes, "materials": mats,
         "buffers": [{"byteLength": len(bin_)}], "bufferViews": bvs, "accessors": accs}
    if ext_used: g["extensionsUsed"] = sorted(ext_used)
    js = json.dumps(g, separators=(",", ":")).encode()
    js += b" " * ((4 - len(js) % 4) % 4)
    while len(bin_) % 4: bin_.append(0)
    with open(path, "wb") as f:
        f.write(struct.pack("<III", 0x46546C67, 2, 12 + 8 + len(js) + 8 + len(bin_)))
        f.write(struct.pack("<II", len(js), 0x4E4F534A)); f.write(js)
        f.write(struct.pack("<II", len(bin_), 0x004E4942)); f.write(bytes(bin_))
    return sum(len(I) // 3 for (_, _, I) in per.values())

# ---------------------------------------------------------------------
# 乱数 (アプリの CameraWork.SplitMix と同じ)
# ---------------------------------------------------------------------
class SplitMix:
    def __init__(self, seed): self.s = seed & 0xFFFFFFFFFFFFFFFF
    def next(self):
        M = 0xFFFFFFFFFFFFFFFF
        self.s = (self.s + 0x9E3779B97F4A7C15) & M
        z = self.s
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & M
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & M
        z = z ^ (z >> 31)
        return (z >> 11) / float(1 << 53)

# ---------------------------------------------------------------------
# 動き (アプリの SpaceBattle.swift と同じ式)
# ---------------------------------------------------------------------
DUR, FPS, KEY_DT = 12.0, 24.0, 0.25
def v3(x, y, z): return [x, y, z]
def add(a, b): return [a[0] + b[0], a[1] + b[1], a[2] + b[2]]
def sub(a, b): return [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
def mul(a, s): return [a[0] * s, a[1] * s, a[2] * s]
def length(a): return math.sqrt(a[0] ** 2 + a[1] ** 2 + a[2] ** 2)
def norm(a): l = length(a) or 1; return mul(a, 1 / l)
def cross(a, b): return [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]
def lerp(a, b, s): return add(a, mul(sub(b, a), s))
def smooth(x): x = max(0.0, min(1.0, x)); return x * x * (3 - 2 * x)

CARRIER_A = [-40.0, 0.0, 40.0]; CARRIER_Y = [-4.0, 6.0, -2.0]
CRUISER_X = [-24.0, 2.0, 26.0]; CRUISER_Y = [6.0, -4.0, 10.0]

def carrier_pos(j, t):
    a = math.radians(CARRIER_A[j])
    return [30 * math.sin(a), CARRIER_Y[j], 30 * math.cos(a) + 0.8 * t]

def cruiser_pos(i, t): return [CRUISER_X[i], CRUISER_Y[i], 110 - 4.5 * t]

def defender_pos(j, k, t):
    c = carrier_pos(j, t)
    R = 7 + (k % 2) * 1.5; ph = 2 * math.pi * k / 8 + 0.9 * t; h = ((k % 3) - 1) * 1.2
    orbit = add(c, [R * math.cos(ph), h, R * math.sin(ph)])
    tb = 2.2 + 0.12 * (j * 8 + k)
    if t <= tb: return orbit
    c0 = carrier_pos(j, tb); ph0 = 2 * math.pi * k / 8 + 0.9 * tb
    start = add(c0, [R * math.cos(ph0), h, R * math.sin(ph0)])
    goal = [c0[0] * 0.6 + ((k % 4) - 1.5) * 6, c0[1] + ((k // 4) - 0.5) * 6 + 3 * math.sin(k), 70.0]
    dirv = norm(sub(goal, start)); side = norm(cross(dirv, [0, 1, 0]))
    u = t - tb
    attack = add(add(start, mul(dirv, 11 * u)), add(mul(side, 1.5 * math.sin(2.2 * u + k)), [0, 0.8 * math.sin(1.7 * u + 2 * k), 0]))
    return lerp(orbit, attack, smooth(u / 1.2))

def attacker_pos(m, t):
    i = m % 3; a0 = cruiser_pos(i, 0)
    v = 7.0 + 0.3 * (m % 4)
    off = [((m % 4) - 1.5) * 3.5, ((m // 4) % 2) * 3 - 1.5, -8 - 2 * (m // 8)]
    return add(add(a0, off), [2.0 * math.sin(1.3 * t + m), 1.2 * math.sin(1.7 * t + 2 * m), -v * t])

def velocity(f, t):
    e = 0.02
    return mul(sub(f(min(DUR + 1, t + e)), f(t - e)), 1 / (2 * e))

def heading(f, t, prev=None, bank=True):
    """進む向きから回転 [度] (yaw, pitch, roll)。回転の度数は前の値とつなぐ"""
    v = norm(velocity(f, t))
    yaw = math.degrees(math.atan2(v[0], v[2])); pitch = -math.degrees(math.asin(max(-1, min(1, v[1]))))
    roll = 0.0
    if bank:
        v2 = norm(velocity(f, t + 0.15)); y2 = math.degrees(math.atan2(v2[0], v2[2]))
        dy = (y2 - yaw + 540) % 360 - 180
        roll = max(-55.0, min(55.0, -dy * 6))
    if prev is not None:
        while yaw - prev[1] > 180: yaw -= 360
        while yaw - prev[1] < -180: yaw += 360
    return [pitch, yaw, roll]

def r4(a): return [round(x, 4) for x in a]

def ship_keys(f, kill=None):
    keys = []; prev = None
    n = int(round(DUR / KEY_DT))
    for k in range(n + 1):
        t = k * KEY_DT
        rot_ = heading(f, t, prev); prev = rot_
        key = {"time": round(t, 4), "position": r4(f(t)), "rotation": r4(rot_)}
        keys.append(key)
    if kill is not None:      # 撃墜: その時刻で見えなくなる (大きさ 0)
        sk = {0.0: [1, 1, 1], round(kill - 0.1, 4): [1, 1, 1], round(kill - 0.05, 4): [1, 1, 1],
              round(kill, 4): [0.001, 0.001, 0.001]}
        for k in keys:
            if k["time"] in sk: k["scale"] = sk.pop(k["time"])
        keys += [{"time": t, "scale": v} for t, v in sk.items()]
        keys.sort(key=lambda k: k["time"])
    return keys

def make_scene(seed=7):
    rng = SplitMix(seed)
    objs = []; mats = {}
    def M(name, d): mats[name] = d
    M("ship", {"type": "pbr", "albedo": [0.6, 0.6, 0.6], "metallic": 0.3, "roughness": 0.5})
    M("bolt_red", {"type": "emissive", "emission": [1.0, 0.12, 0.06], "emissionStrength": 12})
    M("bolt_cyan", {"type": "emissive", "emission": [0.25, 0.9, 1.0], "emissionStrength": 12})
    M("blast", {"type": "emissive", "emission": [1.0, 0.55, 0.15], "emissionStrength": 10})
    M("star", {"type": "emissive", "emission": [1.0, 0.97, 0.9], "emissionStrength": 6})

    def ship(name, file, keys, scale=None):
        o = {"type": "mesh", "name": name, "material": "ship",
             "mesh": {"file": "ships/" + file + ".glb", "useFileMaterials": True},
             "transform": {"position": keys[0]["position"], "rotation": keys[0]["rotation"], "scale": [1, 1, 1]}}
        o["animation"] = {"interpolation": "catmullrom", "keyframes": keys}
        objs.append(o)

    # 守備側
    objs.append({"type": "mesh", "name": "守護星", "material": "ship",
                 "mesh": {"file": "ships/d_fortress.glb", "useFileMaterials": True},
                 "transform": {"position": [0, 0, 0], "rotation": [8, 0, 0], "scale": [1, 1, 1]},
                 "animation": {"interpolation": "linear", "keyframes": [
                     {"time": 0, "rotation": [8, 0, 0]}, {"time": DUR, "rotation": [8, 18, 0]}]}})
    for j in range(3):
        keys = [{"time": round(t * 0.5, 4), "position": r4(carrier_pos(j, t * 0.5)), "rotation": [0, 0, (j - 1) * 4]}
                for t in range(int(DUR / 0.5) + 1)]
        ship("守備母艦%d" % (j + 1), "d_carrier", keys)
    KILLS_D = {(1, 1): 6.6, (0, 3): 9.5}       # 撃墜される守備機 (母艦番号, 機番号): 時刻
    KILLS_A = {5: 5.8, 11: 7.4}                 # 撃墜される攻撃機
    for j in range(3):
        for k in range(8):
            f = lambda t, j=j, k=k: defender_pos(j, k, t)
            ship("守備機%d-%d" % (j + 1, k + 1), "d_fighter", ship_keys(f, KILLS_D.get((j, k))))
    # 攻撃側
    for i in range(3):
        keys = [{"time": round(t * 0.5, 4), "position": r4(cruiser_pos(i, t * 0.5)), "rotation": [0, 180, (i - 1) * -5]}
                for t in range(int(DUR / 0.5) + 1)]
        ship("攻撃巡洋艦%d" % (i + 1), "a_cruiser", keys)
    for m in range(16):
        f = lambda t, m=m: attacker_pos(m, t)
        ship("攻撃機%d" % (m + 1), "a_fighter", ship_keys(f, KILLS_A.get(m)))

    # 光弾 (撃つ瞬間だけ見える細い光の棒)
    shots = []
    for j in range(3):
        for k in range(8):
            tb = 2.2 + 0.12 * (j * 8 + k)
            t = tb + 1.0 + rng.next() * 0.8
            while t < DUR - 0.5 and len(shots) < 60:
                kill = KILLS_D.get((j, k))
                if kill is None or t < kill - 0.1:
                    shots.append(("bolt_red", lambda tt, j=j, k=k: defender_pos(j, k, tt), t))
                t += 1.4 + rng.next() * 1.6
    for m in range(16):
        t = 3.5 + rng.next() * 1.2
        while t < DUR - 0.5:
            kill = KILLS_A.get(m)
            if kill is None or t < kill - 0.1:
                shots.append(("bolt_cyan", lambda tt, m=m: attacker_pos(m, tt), t))
            t += 1.3 + rng.next() * 1.5
    for n, (matname, f, t) in enumerate(shots):
        p = f(t); d = norm(velocity(f, t))
        a = aim_euler(d)
        start = add(p, mul(d, 1.6)); end = add(start, mul(d, 22))
        hide = [0.001, 0.001, 0.001]; show = [1, 1, 1]
        objs.append({"type": "cylinder", "name": "光弾%d" % (n + 1), "material": matname, "radius": 0.06, "height": 2.2,
                     "transform": {"position": r4(start), "rotation": r4(a), "scale": hide},
                     "animation": {"interpolation": "linear", "keyframes": [
                         {"time": 0, "position": r4(start), "scale": hide},
                         {"time": round(t - 0.01, 4), "position": r4(start), "scale": hide},
                         {"time": round(t, 4), "position": r4(start), "scale": show},
                         {"time": round(t + 0.36, 4), "position": r4(end), "scale": show},
                         {"time": round(t + 0.37, 4), "position": r4(end), "scale": hide}]}})
    # 爆発 (撃墜の位置で光の球がふくらんで消える)
    booms = [(defender_pos(j, k, t), t) for (j, k), t in KILLS_D.items()] + [(attacker_pos(m, t), t) for m, t in KILLS_A.items()]
    for n, (p, t) in enumerate(booms):
        hide = [0.001, 0.001, 0.001]
        objs.append({"type": "sphere", "name": "爆発%d" % (n + 1), "material": "blast", "radius": 1.0,
                     "transform": {"position": r4(p), "scale": hide},
                     "animation": {"interpolation": "smooth", "keyframes": [
                         {"time": 0, "scale": hide}, {"time": round(t - 0.01, 4), "scale": hide},
                         {"time": round(t + 0.15, 4), "scale": [1.6, 1.6, 1.6]},
                         {"time": round(t + 0.6, 4), "scale": [2.8, 2.8, 2.8]},
                         {"time": round(t + 0.9, 4), "scale": hide}]}})
    # 星空 (遠くの小さな光の点)
    for n in range(140):
        z = rng.next() * 2 - 1; a = rng.next() * 2 * math.pi; r = math.sqrt(1 - z * z)
        p = mul([r * math.cos(a), z, r * math.sin(a)], 420)
        objs.append({"type": "sphere", "name": "星%d" % (n + 1), "material": "star", "radius": round(0.5 + rng.next() * 0.9, 3),
                     "transform": {"position": r4(p)}})

    cam = camera_keys()
    return {
        "settings": {"width": 1280, "height": 540, "samplesPerPixel": 48, "maxDepth": 6, "gamma": 2.2, "toneMapping": "aces"},
        "camera": {"position": cam[0]["position"], "target": cam[0]["target"], "up": [0, 1, 0], "fov": 48, "aperture": 0,
                   "animation": {"interpolation": "linear", "keyframes": cam}},
        "lights": [{"type": "ambient", "color": [0.35, 0.4, 0.6], "intensity": 0.12, "castShadows": False},
                   {"type": "directional", "position": [60, 40, 120], "direction": [-0.35, -0.3, -0.89],
                    "color": [1.0, 0.95, 0.88], "intensity": 3.0, "radius": 0.02, "castShadows": True}],
        "materials": mats, "objects": objs,
        "animation": {"duration": DUR, "fps": FPS, "startTime": 0, "endTime": DUR, "outputFormat": "mp4"},
        "skybox": {"type": "gradient", "topColor": [0.004, 0.006, 0.02], "bottomColor": [0.0, 0.0, 0.004],
                   "intensity": 1.0, "lightScale": 0.0, "fogDensity": 0.0}}

# ---------------------------------------------------------------------
# カメラのカット割り (カットの境目は 0.001 秒差のキー 2 つで瞬間的に切り替える)
# ---------------------------------------------------------------------
SHOTS = [0.0, 3.2, 6.4, 8.8, DUR]
def camera_at(t):
    if t < SHOTS[1]:          # 1) 遠景: 攻撃艦隊の後ろから、前方の要塞星へ
        u = t / SHOTS[1]
        return lerp([70, 18, 150], [40, 10, 128], smooth(u)), lerp([0, 4, 100], [0, 2, 80], u)
    if t < SHOTS[2]:          # 2) 攻撃機の後ろに付くカメラ (セルフビュー)
        f = lambda tt: attacker_pos(1, tt)
        p = f(t); fw = norm(velocity(f, t))
        return add(add(p, mul(fw, -3.2)), [0, 0.9, 0]), add(p, mul(fw, 14))
    if t < SHOTS[3]:          # 3) 迎え撃つ守備機の斜め後ろ
        f = lambda tt: defender_pos(1, 2, tt)
        p = f(t); fw = norm(velocity(f, t)); side = norm(cross(fw, [0, 1, 0]))
        return add(add(add(p, mul(fw, -5.5)), mul(side, 2.2)), [0, 1.3, 0]), add(p, mul(fw, 12))
    # 4) 巡洋艦の下から回り込み、要塞星を見せる
    u = (t - SHOTS[3]) / (DUR - SHOTS[3])
    c = cruiser_pos(1, t); a = math.radians(-60 + 100 * smooth(u))
    pos = add(c, [18 * math.sin(a), -5 + 3 * u, 18 * math.cos(a)])
    return pos, lerp(c, [0, 0, 0], smooth(u))

def camera_keys():
    keys = []
    for s in range(len(SHOTS) - 1):
        a, b = SHOTS[s], SHOTS[s + 1]
        last = s == len(SHOTS) - 2
        n = max(2, int(round((b - a) * 12)))                       # 1/12 秒ごと
        times = [a + (b - a) * k / n for k in range(n)] + [b if last else b - 0.001]
        for t in times:
            p, g = camera_at(t)
            keys.append({"time": round(t, 4), "position": r4(p), "target": r4(g)})
    return keys

def swift_spec(path, spec):
    # 部品 1 つを 1 行に (JSON の改行は空白扱いなので、そのまま読める)
    lines = []
    for name, sp in spec.items():
        lines.append(json.dumps(name) + ':{"materials":' + json.dumps(sp["materials"]) + ',"parts":[')
        lines += [json.dumps(p) + ("," if i < len(sp["parts"]) - 1 else "") for i, p in enumerate(sp["parts"])]
        lines.append("]},")
    lines[-1] = "]}"
    with open(path, "w") as f:
        f.write("// このファイルは example_scenes/make_space_battle.py が作りました (船の設計図)。手で直さないでください。\n")
        f.write("enum SpaceBattleSpec {\n    static let ships = #\"\"\"\n{\n")
        f.write("\n".join(lines) + "\n}\n")
        f.write("\"\"\"#\n}\n")

if __name__ == "__main__":
    spec = ships()
    os.makedirs(os.path.join(OUT, "ships"), exist_ok=True)
    for name, s in spec.items():
        n = write_glb(os.path.join(OUT, "ships", name + ".glb"), name, s)
        print("%-11s 三角形 %d" % (name, n))
    scene = make_scene()
    with open(os.path.join(OUT, "space_battle.json"), "w") as f:
        json.dump(scene, f, ensure_ascii=False, indent=1)
    print("objects", len(scene["objects"]), "camera keys", len(scene["camera"]["animation"]["keyframes"]))
    if "--swift" in sys.argv:
        swift_spec(sys.argv[sys.argv.index("--swift") + 1], spec)
