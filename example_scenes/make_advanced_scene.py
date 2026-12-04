#!/usr/bin/env python3
"""
make_advanced_scene.py
--------------------------------------------------------------
SDF(合成演算・ねじれ) / ボクセル / ポリゴンメッシュ(OBJ) のデモシーンを生成します。
  python3 make_advanced_scene.py  →  advanced_scene.json と torusknot.obj

学習ポイント
  ・SDF の式は JSON の木構造: 変形(twist)の中に図形(box)、のように入れ子にする
  ・ボクセルは文字の2次元配列を層ごとに並べるだけ
  ・OBJ は頂点(v)と面(f)を書いた単純なテキスト。ここでは数式で結び目の管を作る
"""
import json, math

# ---------- OBJ: トーラス結び目 (3,2) の管 ----------
def write_torus_knot(path, segs=240, sides=18, p=2, q=3, tube=0.32):
    def curve(t):
        r = 2 + math.cos(q * t)
        return (r * math.cos(p * t), r * math.sin(p * t), -math.sin(q * t))
    verts, faces = [], []
    for i in range(segs):
        t = 2 * math.pi * i / segs
        c, c2 = curve(t), curve(t + 1e-3)
        T = [c2[k] - c[k] for k in range(3)]
        tl = math.sqrt(sum(x * x for x in T)); T = [x / tl for x in T]
        ref = (0, 0, 1) if abs(T[2]) < 0.9 else (1, 0, 0)
        N = [T[1]*ref[2]-T[2]*ref[1], T[2]*ref[0]-T[0]*ref[2], T[0]*ref[1]-T[1]*ref[0]]
        nl = math.sqrt(sum(x * x for x in N)); N = [x / nl for x in N]
        B = [T[1]*N[2]-T[2]*N[1], T[2]*N[0]-T[0]*N[2], T[0]*N[1]-T[1]*N[0]]
        for j in range(sides):
            a = 2 * math.pi * j / sides
            verts.append(tuple(c[k] + tube * (math.cos(a) * N[k] + math.sin(a) * B[k]) for k in range(3)))
    for i in range(segs):
        for j in range(sides):
            a = i * sides + j + 1
            b = ((i + 1) % segs) * sides + j + 1
            c = ((i + 1) % segs) * sides + (j + 1) % sides + 1
            d = i * sides + (j + 1) % sides + 1
            faces.append((a, b, c, d))           # 4角形 (読み込み側で三角形に分割される)
    with open(path, "w") as f:
        f.write("# torus knot\n")
        for v in verts: f.write("v %.5f %.5f %.5f\n" % v)
        for q_ in faces: f.write("f %d %d %d %d\n" % q_)
write_torus_knot("torusknot.obj")

# ---------- ボクセル: 色分けした中空の球 ----------
N = 18; c = (N - 1) / 2
layers = []
for y in range(N):
    rows = []
    for z in range(N):
        row = ""
        for x in range(N):
            d = math.sqrt((x-c)**2 + (y-c)**2 + (z-c)**2)
            if 6.2 <= d <= 8.6 and not (x > c + 2 and z > c + 2 and y > c):   # 殻 + 一部くり抜き
                row += "rgby"[min(3, y * 4 // N)]
            else:
                row += "."
        rows.append(row)
    layers.append(rows)

# ---------- SDF の式 ----------
def N_(type, **kw): kw["type"] = type; return kw
twisted_box = N_("twist", k=75, axis="y", children=[N_("box", size=[1.1, 2.6, 1.1], round=0.05)])
twisted_ring = N_("twist", k=110, axis="x", children=[N_("torus", radius=0.75, innerRadius=0.27)])
mech_part = N_("subtract", children=[
    N_("intersect", children=[N_("box", size=[1.8, 1.8, 1.8], round=0.08), N_("sphere", radius=1.15)]),
    N_("cylinder", radius=0.42, height=4),
    N_("rotate", rotation=[90, 0, 0], children=[N_("cylinder", radius=0.42, height=4)]),
    N_("rotate", rotation=[0, 0, 90], children=[N_("cylinder", radius=0.42, height=4)]),
])
blob = N_("smoothunion", k=0.55, children=[
    N_("translate", position=[-0.55, 0, 0], children=[N_("sphere", radius=0.7)]),
    N_("translate", position=[0.55, 0.25, 0], children=[N_("sphere", radius=0.6)]),
    N_("translate", position=[0, -0.5, 0.2], children=[N_("box", size=[0.9, 0.7, 0.9], round=0.2)]),
])
bent_bar = N_("bend", k=-35, children=[N_("box", size=[3.2, 0.5, 0.5], round=0.12)])

def tf(pos, rot=(0, 0, 0)): return {"position": list(pos), "rotation": list(rot), "scale": [1, 1, 1]}
def spin(a, b, dur): return {"keyframes": [{"time": 0.0, "rotation": list(a)}, {"time": dur, "rotation": list(b)}], "interpolation": "linear"}
DUR = 6.0
objs = []
def add(**kw): kw.setdefault("visible", True); objs.append(kw)

add(type="plane", name="床", material="floor", transform=tf((0, 0, 0)), normal=[0, 1, 0])
add(type="sdf", name="ねじれ柱", material="green", sdf=twisted_box, bounds=[1.2, 1.5, 1.2], stepScale=0.5,
    transform=tf((-5.0, 1.3, -0.5)), animation=spin((0, 0, 0), (0, 360, 0), DUR))
add(type="sdf", name="ねじれ輪", material="yellow", sdf=twisted_ring, bounds=[1.2, 1.2, 1.2], stepScale=0.45,
    transform=tf((-2.6, 1.1, 1.2), (0, 25, 0)), animation=spin((0, 25, 0), (0, 385, 0), DUR))
add(type="sdf", name="機械部品(CSG)", material="red", sdf=mech_part, bounds=[1.1, 1.1, 1.1], stepScale=0.8,
    transform=tf((-0.6, 1.0, -1.2), (20, 0, 0)), animation=spin((20, 0, 0), (20, 360, 0), DUR))
add(type="sdf", name="メタボール", material="mirror", sdf=blob, bounds=[1.6, 1.2, 1.2], stepScale=0.7,
    transform=tf((1.5, 0.9, 1.8)))
add(type="sdf", name="曲げた棒", material="blue", sdf=bent_bar, bounds=[1.8, 1.6, 0.6], stepScale=0.5,
    transform=tf((-1.0, 2.9, 0.5)))
add(type="voxel", name="ボクセル球", material="red", transform=tf((4.0, 1.17, -0.5), (0, 0, 0)),
    voxels={"cellSize": 0.13, "palette": {"r": "red", "g": "green", "b": "blue", "y": "yellow"}, "layers": layers},
    animation=spin((0, 0, 0), (0, 360, 0), DUR))
add(type="mesh", name="トーラス結び目(OBJ)", material="gold", mesh={"file": "torusknot.obj", "fit": 2.6, "smooth": True},
    transform=tf((5.0, 1.3, 2.2), (60, 0, 0)), animation=spin((60, 0, 0), (60, 360, 0), DUR))

materials = {
    "floor": {"type": "phong", "checkerboard": {"colorA": [0.62, 0.64, 0.68], "colorB": [0.62, 0.64, 0.68], "scale": 1.0,
              "gridColor": [0.01, 0.01, 0.01], "lineWidth": 0.035}, "specular": [0.3, 0.3, 0.3], "shininess": 64, "reflectivity": 0.22},
    "red":    {"type": "phong", "albedo": [0.36, 0.045, 0.04], "specular": [0.3, 0.3, 0.3], "shininess": 48, "reflectivity": 0.08},
    "green":  {"type": "phong", "albedo": [0.01, 0.50, 0.09], "specular": [0.5, 0.5, 0.5], "shininess": 96, "reflectivity": 0.12},
    "blue":   {"type": "phong", "albedo": [0.03, 0.12, 0.55], "specular": [0.5, 0.5, 0.5], "shininess": 96, "reflectivity": 0.1},
    "yellow": {"type": "phong", "albedo": [0.68, 0.58, 0.10], "specular": [0.5, 0.5, 0.4], "shininess": 80, "reflectivity": 0.1},
    "gold":   {"type": "metal", "albedo": [0.85, 0.65, 0.2], "fuzz": 0.08, "reflectivity": 0.95},
    "mirror": {"type": "metal", "albedo": [0.95, 0.96, 1.0], "fuzz": 0.0, "reflectivity": 0.97},
}

target = (0.0, 1.2, 0.0); R = 13.0
def cam_pose(t):
    yaw = math.radians(30) * math.sin(2 * math.pi * t / DUR)
    pitch = math.radians(12) + math.radians(8) * math.sin(4 * math.pi * t / DUR)
    return [round(v, 4) for v in (R*math.cos(pitch)*math.sin(yaw), target[1] + R*math.sin(pitch), R*math.cos(pitch)*math.cos(yaw))]
keys = [{"time": i * 0.25, "position": cam_pose(i * 0.25), "target": list(target)} for i in range(int(DUR / 0.25) + 1)]

scene = {
    "settings": {"width": 960, "height": 540, "samplesPerPixel": 64, "maxDepth": 8, "gamma": 2.2, "toneMapping": "none"},
    "camera": {"position": cam_pose(0), "target": list(target), "up": [0, 1, 0], "fov": 42, "aperture": 0.0,
               "animation": {"keyframes": keys, "interpolation": "linear"}},
    "lights": [
        {"type": "ambient", "color": [0.55, 0.65, 0.9], "intensity": 0.28, "castShadows": False},
        {"type": "directional", "direction": [-0.5, -1.0, -0.6], "color": [1.0, 0.97, 0.92], "intensity": 0.9, "radius": 0.05, "castShadows": True},
    ],
    "materials": materials, "objects": objs,
    "animation": {"duration": DUR, "fps": 24, "startTime": 0, "endTime": DUR, "outputFormat": "mp4"},
    "skybox": {"type": "gradient", "topColor": [0.27, 0.53, 1.0], "bottomColor": [0.88, 0.92, 1.0], "intensity": 1.0, "lightScale": 0.3, "fogDensity": 0.012},
}
json.dump(scene, open("advanced_scene.json", "w"), ensure_ascii=False, indent=1)
print("objects:", len(objs))
