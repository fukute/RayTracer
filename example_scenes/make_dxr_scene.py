#!/usr/bin/env python3
"""
make_dxr_scene.py
--------------------------------------------------------------
参考画像 (床に並んだ図形のショーケース) 風のシーン JSON を生成します。
  python3 make_dxr_scene.py  →  showcase_scene.json

学習ポイント: 小さな球が何十個もあるようなシーンは、手で書かずに
プログラム(ループ)で JSON を作ると楽です。
"""
import json, math

# アルベドは「リニア」値。画面での見た目の色 (sRGB) を 2.2乗 したもの
RED, GREEN, YELLOW = [0.36, 0.045, 0.04], [0.01, 0.50, 0.09], [0.68, 0.58, 0.10]

materials = {
    # 床: 明るい地に黒い格子線 (間隔 = 1/scale = 1.0, 線の太さ 0.035)
    "floor":  {"type": "phong", "checkerboard": {"colorA": [0.62, 0.64, 0.68], "colorB": [0.62, 0.64, 0.68], "scale": 1.0,
                                                  "gridColor": [0.01, 0.01, 0.01], "lineWidth": 0.035},
               "specular": [0.3, 0.3, 0.3], "shininess": 64, "reflectivity": 0.22},
    "red":    {"type": "phong", "albedo": RED,    "specular": [0.25, 0.25, 0.25], "shininess": 32, "reflectivity": 0.05},
    "green":  {"type": "phong", "albedo": GREEN,  "specular": [0.5, 0.5, 0.5],   "shininess": 96, "reflectivity": 0.12},
    "yellow": {"type": "phong", "albedo": YELLOW, "specular": [0.5, 0.5, 0.4],   "shininess": 80, "reflectivity": 0.08},
    "mirror": {"type": "metal", "albedo": [0.95, 0.96, 1.0], "fuzz": 0.0, "reflectivity": 0.97},
}

def tf(pos, rot=(0, 0, 0)):
    return {"position": list(pos), "rotation": list(rot), "scale": [1, 1, 1]}

def spin(rot_from, rot_to, duration):
    """一定速度で回転 (0秒→duration秒)。linear にしないと始終で減速してしまう"""
    return {"keyframes": [{"time": 0.0, "rotation": list(rot_from)},
                          {"time": duration, "rotation": list(rot_to)}],
            "interpolation": "linear"}

DUR = 6.0
objs = []
def add(**kw):
    kw.setdefault("visible", True)
    objs.append(kw)

add(type="plane", name="床", material="floor", transform=tf((0, 0, 0)), normal=[0, 1, 0])

# 中央: シェルピンスキーのピラミッド (Y軸で自転)
add(type="sierpinski", name="ピラミッド", material="green", radius=3.6, levels=3,
    transform=tf((0, 0, -0.6)), animation=spin((0, 0, 0), (0, 360, 0), DUR))

# 左奥: 赤い円柱 4本
for k, (x, z) in enumerate([(-5.2, -1.6), (-4.7, -1.1), (-4.2, -1.7), (-3.7, -1.2)]):
    add(type="cylinder", name=f"円柱{k+1}", material="red", radius=0.22, height=2.6, transform=tf((x, 1.3, z)))

# 左: 枠だけの立方体 (自転) と ねじれた輪 (自転)
add(type="holedcube", name="穴あき立方体", material="green", size=[1.9, 1.9, 1.9],
    transform=tf((-3.3, 0.95, 0.8), (0, 0, 0)), animation=spin((0, 0, 0), (0, 360, 0), DUR))
# ねじれた輪: SDF のトーラスを X 軸方向にねじる (twist)
add(type="sdf", name="ねじれ輪", material="yellow", bounds=[1.1, 1.1, 1.1], stepScale=0.45,
    sdf={"type": "twist", "k": 110, "axis": "x", "children": [{"type": "torus", "radius": 0.7, "innerRadius": 0.25}]},
    transform=tf((-1.9, 0.95, 2.1), (0, 20, 0)), animation=spin((0, 20, 0), (0, 380, 0), DUR))

# 手前中央: 鏡面球 3個
for k, (x, y, z, r) in enumerate([(-0.7, 0.85, 2.2, 0.85), (0.7, 0.8, 2.3, 0.8), (0.0, 0.45, 3.4, 0.45)]):
    add(type="sphere", name=f"鏡面球{k+1}", material="mirror", radius=r, transform=tf((x, y, z)))

# 右奥: 大小の鏡面球
for k, (x, y, z, r) in enumerate([(3.0, 0.95, -0.3, 0.95), (2.0, 1.5, -1.2, 0.4), (2.7, 2.3, -1.8, 0.25)]):
    add(type="sphere", name=f"鏡面球{k+4}", material="mirror", radius=r, transform=tf((x, y, z)))

# 右手前: 歯車風のトーラス (X軸まわりに回転)
add(type="gear", name="歯車", material="yellow", radius=0.62, innerRadius=0.27, levels=40,
    transform=tf((2.9, 0.3, 2.4)), animation=spin((0, 0, 0), (0, 360, 0), DUR))

# 右: 緑の球の格子 (4×3×4)
for ix in range(4):
    for iy in range(3):
        for iz in range(4):
            add(type="sphere", name=f"格子球{ix}{iy}{iz}", material="green", radius=0.17,
                transform=tf((4.2 + ix * 0.38 + iz * 0.1, 0.25 + iy * 0.38, 0.6 + iz * 0.38)))

# 右奥: 赤い直方体 (自転)
add(type="box", name="赤い箱", material="red", size=[1.8, 2.4, 1.5],
    transform=tf((5.6, 1.2, -1.8), (0, -15, 0)), animation=spin((0, -15, 0), (0, 345, 0), DUR))

# カメラ: 左右(yaw)と上下(pitch)に首振り。キー間は一定速度の補間なので 0.25秒刻みで円弧に沿わせる
target = (0.0, 1.0, 0.0); R = 10.5
def cam_pose(t):
    yaw = math.radians(35) * math.sin(2 * math.pi * t / DUR)                 # 左右: 1往復
    pitch = math.radians(10) + math.radians(8) * math.sin(4 * math.pi * t / DUR)  # 上下: 2往復
    p = [target[0] + R * math.cos(pitch) * math.sin(yaw),
         target[1] + R * math.sin(pitch),
         target[2] + R * math.cos(pitch) * math.cos(yaw)]
    return [round(v, 4) for v in p]
steps = int(DUR / 0.25)
cam_keys = [{"time": i * 0.25, "position": cam_pose(i * 0.25), "target": list(target)} for i in range(steps + 1)]

scene = {
    "settings": {"width": 960, "height": 540, "samplesPerPixel": 96, "maxDepth": 8, "gamma": 2.2, "toneMapping": "none"},
    "camera": {"position": cam_pose(0), "target": list(target), "up": [0, 1, 0], "fov": 42, "aperture": 0.0,
               "animation": {"keyframes": cam_keys, "interpolation": "linear"}},
    "lights": [
        {"type": "ambient", "color": [0.55, 0.65, 0.9], "intensity": 0.28, "castShadows": False},
        {"type": "directional", "direction": [-0.5, -1.0, -0.6], "color": [1.0, 0.97, 0.92],
         "intensity": 0.9, "radius": 0.05, "castShadows": True},
    ],
    "materials": materials,
    "objects": objs,
    "animation": {"duration": DUR, "fps": 24, "startTime": 0, "endTime": DUR, "outputFormat": "mp4"},
    "skybox": {"type": "gradient", "topColor": [0.27, 0.53, 1.0], "bottomColor": [0.88, 0.92, 1.0], "intensity": 1.0,
               "lightScale": 0.3, "fogDensity": 0.012}   # 背景は明るく見せつつ、物体に当たる環境光は弱める,
}
json.dump(scene, open("showcase_scene.json", "w"), ensure_ascii=False, indent=2)
print("objects:", len(objs))
