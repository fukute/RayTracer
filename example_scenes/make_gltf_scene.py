#!/usr/bin/env python3
"""
make_gltf_scene.py
--------------------------------------------------------------
glTF モデルを並べたショールームのシーンを生成します。
  python3 make_gltf_scene.py  →  gltf_showroom.json

モデルは example_scenes/models/ の下に、ダウンロードした zip を展開して置いてください:
  models/ferrari/scene.gltf (+ scene.bin, textures/)
  models/binoculars/scene.gltf
  models/dagger/scene.gltf
  models/beacon/scene.gltf
mesh の主なオプション:
  fit       … 最大幅をこの大きさにそろえる
  anchor    … "bottom" で底面を床 (y=0) に置く
  hideNodes … 名前にこの文字を含むノードを読まない (Sketchfab の背景の板など)
  maxTextureSize … テクスチャの最大辺 (メモリ節約)
"""
import json, math

def tf(pos, rot=(0, 0, 0)): return {"position": list(pos), "rotation": list(rot), "scale": [1, 1, 1]}
DUR = 8.0
def spin(a, b): return {"keyframes": [{"time": 0.0, "rotation": list(a)}, {"time": DUR, "rotation": list(b)}], "interpolation": "linear"}

objs = [
    {"type": "plane", "name": "床", "material": "floor", "normal": [0, 1, 0], "visible": True, "transform": tf((0, 0, 0))},
    {"type": "mesh", "name": "Ferrari F40", "material": "fallback", "visible": True,
     "mesh": {"file": "models/ferrari/scene.gltf", "fit": 4.4, "anchor": "bottom", "maxTextureSize": 2048},
     "transform": tf((0, 0, 0), (0, -30, 0))},
    {"type": "mesh", "name": "双眼鏡", "material": "fallback", "visible": True,
     "mesh": {"file": "models/binoculars/scene.gltf", "fit": 0.9, "anchor": "bottom", "maxTextureSize": 2048},
     "transform": tf((-2.6, 0, 2.0), (0, 40, 0)), "animation": spin((0, 40, 0), (0, 400, 0))},
    {"type": "mesh", "name": "短剣", "material": "fallback", "visible": True,
     "mesh": {"file": "models/dagger/scene.gltf", "fit": 1.3, "anchor": "bottom", "maxTextureSize": 2048},
     "transform": tf((2.7, 0, 1.9), (0, -20, 0)), "animation": spin((0, -20, 0), (0, 340, 0))},
    {"type": "mesh", "name": "航路標識灯", "material": "fallback", "visible": True,
     "mesh": {"file": "models/beacon/scene.gltf", "fit": 1.2, "anchor": "bottom", "hideNodes": ["bg"]},
     "transform": tf((-3.2, 0, -1.2))},
]

materials = {
    "floor": {"type": "phong", "checkerboard": {"colorA": [0.62, 0.64, 0.68], "colorB": [0.62, 0.64, 0.68], "scale": 1.0,
              "gridColor": [0.01, 0.01, 0.01], "lineWidth": 0.03},
              "specular": [0.3, 0.3, 0.3], "shininess": 64, "reflectivity": 0.22},
    "fallback": {"type": "phong", "albedo": [0.5, 0.5, 0.5], "specular": [0.3, 0.3, 0.3], "shininess": 32},
}

target = (0.0, 0.7, 0.3); R = 8.5
def cam(t):
    yaw = math.radians(25) + math.radians(35) * math.sin(2 * math.pi * t / DUR)
    pitch = math.radians(14) + math.radians(6) * math.sin(4 * math.pi * t / DUR)
    return [round(v, 4) for v in (target[0] + R*math.cos(pitch)*math.sin(yaw), target[1] + R*math.sin(pitch),
                                  target[2] + R*math.cos(pitch)*math.cos(yaw))]
keys = [{"time": i * 0.25, "position": cam(i * 0.25), "target": list(target)} for i in range(int(DUR / 0.25) + 1)]

scene = {
    "settings": {"width": 960, "height": 540, "samplesPerPixel": 64, "maxDepth": 8, "gamma": 2.2, "toneMapping": "none"},
    "camera": {"position": cam(0), "target": list(target), "up": [0, 1, 0], "fov": 40, "aperture": 0.0,
               "animation": {"keyframes": keys, "interpolation": "linear"}},
    "lights": [
        {"type": "ambient", "color": [0.55, 0.65, 0.9], "intensity": 0.3, "castShadows": False},
        {"type": "directional", "direction": [-0.5, -1.0, -0.6], "color": [1.0, 0.97, 0.92], "intensity": 1.0,
         "radius": 0.05, "castShadows": True},
    ],
    "materials": materials, "objects": objs,
    "animation": {"duration": DUR, "fps": 24, "startTime": 0, "endTime": DUR, "outputFormat": "mp4"},
    "skybox": {"type": "gradient", "topColor": [0.27, 0.53, 1.0], "bottomColor": [0.88, 0.92, 1.0], "intensity": 1.0,
               "lightScale": 0.5, "fogDensity": 0.01},
}
json.dump(scene, open("gltf_showroom.json", "w"), ensure_ascii=False, indent=1)
print("objects:", len(objs))
