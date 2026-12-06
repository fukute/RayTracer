> These are the feature notes and learning memos written during development (including AI-generated text).
> This is the English version of [DEVELOPMENT_NOTES.md](DEVELOPMENT_NOTES.md) (日本語).
> For an overview see the [README](../README.md); for future plans see the [ROADMAP](../ROADMAP.md).
> Paths are relative to the top folder of the repository.

# 🎬 Ray Tracer for macOS

A full path-tracing ray tracer that runs from Xcode.
It loads JSON scene files and supports shading, texture mapping, animation and MP4 output.

---

## ✨ Main features

| Feature | Details |
|------|------|
| **Rendering** | Path tracing + Next Event Estimation (global illumination) |
| **Shading** | Phong / Lambertian / Cook-Torrance PBR |
| **Materials** | Solid / mirror / transparent (glass) / emissive / PBR |
| **Textures** | Image textures / checkerboard / normal maps / roughness maps |
| **Geometry** | Sphere / box / plane / cylinder / torus (and more, see below) |
| **Lights** | Ambient / point / directional / area / spot (several at once, soft shadows) |
| **Camera** | Depth of field / keyframe animation |
| **Animation** | Keyframe interpolation for objects, cameras and lights |
| **Output** | PNG / **MP4 video** / PNG sequence |
| **Tone mapping** | ACES Filmic / Reinhard / none |
| **Acceleration** | BVH (Bounding Volume Hierarchy) / parallel rendering with Swift concurrency |

---

## 🛠 Setup

### Requirements
- macOS 14.0 (Sonoma) or later — Apple silicon and Intel Macs
- Xcode 15.4 or later
- Swift 5.10 or later

### Build

```bash
# 1. Open the project in Xcode
open RayTracer.xcodeproj

# 2. Product → Run (⌘R)
```

> ⚠️ **Signing**: set the Team to your own account under Signing & Capabilities in Xcode.

---

## 🎯 Quick start

1. Start the app and click **"Create Sample Scene"** in the left panel
2. Choose where to save it; it is loaded automatically and a preview appears
3. Render step by step with **"Preview"** → **"Medium"** → **"Full quality"**

---

## 📄 JSON scene format

```json
{
  "settings": {
    "width": 1920,
    "height": 1080,
    "samplesPerPixel": 256,
    "maxDepth": 12,
    "gamma": 2.2,
    "toneMapping": "aces"
  },
  "camera": {
    "position": [0, 3, 8],
    "target":   [0, 0, 0],
    "up":       [0, 1, 0],
    "fov": 50,
    "aperture": 0.05,
    "focusDistance": 8.0
  },
  "skybox": {
    "type": "procedural",
    "intensity": 1.0
  },
  "lights": [
    { "type": "ambient",     "color": [0.1,0.1,0.15], "intensity": 1.0 },
    { "type": "directional", "direction": [0.5,-1,-0.3], "color": [1,0.95,0.85], "intensity": 2.5, "castShadows": true },
    { "type": "point",       "position": [-3,4,2], "color": [0.5,0.8,1], "intensity": 30, "radius": 0.2 },
    { "type": "spot",        "position": [0,6,0],  "direction": [0,-1,0], "color": [1,0.9,0.7], "intensity": 80, "spotAngle": 25, "spotFalloff": 10 },
    { "type": "area",        "position": [3,4,0],  "color": [0.8,0.6,1], "intensity": 20, "radius": 1.5 }
  ],
  "materials": {
    "glass":  { "type": "glass",    "albedo": [0.95,0.98,1], "ior": 1.52 },
    "mirror": { "type": "metal",    "albedo": [0.98,0.98,0.98], "fuzz": 0.0 },
    "gold":   { "type": "metal",    "albedo": [1,0.78,0.35], "fuzz": 0.05 },
    "matte":  { "type": "diffuse",  "albedo": [0.8,0.2,0.1] },
    "glow":   { "type": "emissive", "emission": [1,0.5,0], "emissionStrength": 5.0 },
    "floor":  { "type": "phong",    "checkerboard": {"colorA":[0.9,0.9,0.9],"colorB":[0.1,0.1,0.1],"scale":5}, "shininess": 32 },
    "pbr":    { "type": "pbr",      "albedo": [0.6,0.6,0.65], "roughness": 0.3, "metallic": 0.9 }
  },
  "objects": [
    { "type": "plane",    "material": "floor",  "transform": {"position":[0,-1,0]}, "normal": [0,1,0] },
    { "type": "sphere",   "material": "glass",  "transform": {"position":[0,0,0]},  "radius": 1.0 },
    { "type": "sphere",   "material": "mirror", "transform": {"position":[-2.5,0,0]}, "radius": 1.0 },
    { "type": "torus",    "material": "gold",   "transform": {"position":[0,0,-3],"rotation":[90,0,0]}, "radius": 1.2, "innerRadius": 0.3 },
    { "type": "cylinder", "material": "pbr",    "transform": {"position":[4,0,-1]}, "radius": 0.6, "height": 2.0 }
  ],
  "animation": {
    "duration": 5.0,
    "fps": 24,
    "outputFormat": "mp4"
  }
}
```

Rotations are Euler angles in degrees, applied as `T · Ry · Rx · Rz · S`. The `direction` of a directional light is the direction the light travels.

---

## 🎨 Material types

| type | Description | Key parameters |
|------|------|---------------|
| `diffuse`  | Lambertian diffuse | `albedo` |
| `phong`    | Phong shading | `albedo`, `specular`, `shininess`, `reflectivity` |
| `metal`    | Metal / mirror | `albedo`, `fuzz` (0 = perfect mirror), `reflectivity` |
| `glass`    | Glass / transparent | `ior` (1.0 = air, 1.52 = glass, 2.4 = diamond), `transparency` |
| `emissive` | Light-emitting | `emission`, `emissionStrength` |
| `pbr`      | PBR (Cook-Torrance) | `albedo`, `roughness`, `metallic` |

Specify albedo colors as **linear** values (gamma is applied to the final output; raise sRGB values to the power 2.2).

---

## 🎬 Animation

Objects, cameras and lights can all be animated with keyframes:

```json
"animation": {
  "keyframes": [
    { "time": 0.0, "position": [0,0,0], "rotation": [0,0,0] },
    { "time": 2.5, "position": [0,2,0], "rotation": [0,180,0] },
    { "time": 5.0, "position": [0,0,0], "rotation": [0,360,0] }
  ],
  "interpolation": "smooth"
}
```

`interpolation`: `smooth` (eases at each key, default) / `linear` (constant speed) / `catmullrom` (a curve that passes through the keys without stopping).
To export MP4, choose **"Export Animation"** → **"MP4 video"** in the left panel.

---

## 🏃 Performance tips

- Lower SPP (samplesPerPixel) for speed (preview: 4, final: 128–512)
- Set `maxDepth` to 6–12 (higher for scenes with lots of glass and mirrors)
- Render one full-quality frame to check quality before exporting an animation
- On Apple silicon all cores are used automatically

---

## 📁 Project structure (main parts)

```
RayTracer/
├── Core/        # math, shapes, materials, lights, path tracer, Metal GPU tracer, glTF loader,
│                # animation (AnimClip), camera work, scene exporter, space battle generator, localization
├── Editor/      # scene editor (3 orthographic views + perspective, inspector, timeline)
├── GLTFEditor/  # glTF editor (nodes, materials, lights, cameras, free-form deformation, timeline)
├── UI/          # main window (SwiftUI) and view model
└── Models/      # JSON scene model (Codable)
ports/           # portable C++ core and Qt edition (Windows / Linux / iPhone / iPad / Android)
```

---

## Scene editor

Open it with **Editors ▸ Open Scene Editor (⇧⌘E)** or the cube icon in the main toolbar.

### Layout
A 4-way split of top, front and right orthographic views plus a perspective view. Outliner on the left, inspector on the right, timeline at the bottom.
Edits in any view stay in sync everywhere (`EditorState` is the single source of truth).

### Mouse and keys (Blender / Unity style)
| Action | Effect |
|---|---|
| Left click | Select |
| Drag the object / an axis arrow | Move (an arrow restricts to that axis) |
| G / R / S | Move / rotate / scale tool |
| Right click | Add, duplicate, delete, edit material, insert key, show/hide, align camera |
| Middle button or Option+drag | Perspective: orbit / orthographic: pan |
| Wheel / pinch | Zoom (Shift+wheel pans) |
| W | Wireframe ⇔ solid |
| F | Focus on the selection |
| Delete / Shift+D | Delete / duplicate |
| ⌘Z / ⇧⌘Z | Undo / redo |
| I / Space | Insert key / play-stop (when a 3D view has focus) |

### Numeric input
Position, rotation, scale, colors and material values can be typed in the inspector; dragging a field label changes the value continuously.
Cameras also take azimuth / elevation / distance around the target and roll; lights take a direction as a vector or as azimuth / elevation.

### Editing animation
- Timeline: click the ruler to move in time, drag ◆ to move a key, right-click to delete
- Moving something that already has keys adds a key at the current time automatically (auto key)
- Interpolation: smooth / constant speed / curve (Catmull-Rom)
- "To Renderer" sends the scene to the main window for preview and MP4 export

### Shapes
| type | Content |
|---|---|
| `sierpinski` | Sierpinski pyramid (`radius` = edge length, `levels` = depth) |
| `cubeframe` | Cube frame (`size[0]` = edge, `innerRadius` = bar radius) |
| `holedcube` | Cube carved by spheres (CSG) |
| `gear` | Gear (`radius`, `innerRadius`, `levels` = teeth) |
| `sdf` | Signed-distance expression tree: shapes `sphere/box/torus/cylinder/plane`, operations `union/intersect/subtract/smoothunion/smoothsubtract`, deformations `twist/bend/translate/rotate/scale/shell`. `bounds` = half size of the render box, `stepScale` = accuracy |
| `voxel` | `voxels.layers[y][z][x]` characters select cells; `palette` maps characters to material names. Fast 3D-DDA traversal |
| `mesh` | `mesh.file` = `.obj` / `.stl` / `.gltf` / `.glb` (relative to the JSON). `fit` resizes, `anchor: "bottom"` puts it on the floor, `smooth` smooths normals |

Example twist: `{"type":"twist","k":75,"axis":"y","children":[{"type":"box","size":[1,2.6,1]}]}` (k = degrees per unit).
Demo: `example_scenes/advanced_scene.json` (regenerate with `make_advanced_scene.py`, which also writes `torusknot.obj`).

### Realism (floor reflections and shadows)
- Infinite planes are kept outside the BVH (`World.unbounded`), so the whole floor shows reflections and shadows
- Soft shadows: give the sun a size (`radius`) to blur shadow edges
- Fresnel reflection on the floor (`reflectivity` is the base value)
- Grid-line fade and distance fog (`skybox.fogDensity`); `skybox.lightScale` separates background brightness from the ambient light it casts
- The floor height is the y of the plane's `transform.position`

### Multicore rendering and fast start
- The image is split into 16×16 tiles shared by all cores; samples are taken in rounds (1, 2, 4, 8…), so the first picture appears immediately and progress updates during each round
- Heavy shapes (meshes, voxels, SDFs) are cached and not rebuilt for every frame
- Debug builds are optimized (`-O`) because unoptimized rendering is more than 10× slower

### glTF / GLB models
- **Open directly**: choose `.gltf` / `.glb` / `.obj` / `.stl` with "Open" in the main window to view it in a test scene with floor, sun, sky and camera
- **Add to a scene**: "Add ▸ 3D model…" in the editor, or `"type": "mesh", "mesh": {"file": "models/car/scene.gltf", "fit": 4, "anchor": "bottom"}`
- Supports `.gltf` (+ `.bin` / images / data URIs) and `.glb`, node hierarchies, strips and fans, all accessor types, PBR materials (base color, metal/roughness, normal maps, emission, MASK/BLEND, `KHR_materials_transmission`, `ior`, `clearcoat`, `emissive_strength`, `KHR_texture_transform`), WebP textures, lights (`KHR_lights_punctual`), cameras and animations (LINEAR / STEP / CUBICSPLINE)
- Mesh options: `fit`, `anchor`, `maxTextureSize` (default 2048), `hideNodes`, `useFileMaterials`, `useFileLights`, `useFileCamera`, `playAnimation`, `animationIndex`, `animationSpeed`, `loop`
- Fast triangle meshes with a SAH BVH handle models with ~700k polygons

## glTF editor

Open it with **Editors ▸ Open glTF Editor (⇧⌘G)** or the box icon in the main toolbar. The layout matches the scene editor.

| Part | Content |
|---|---|
| Left: nodes | The node hierarchy. Click to select, eye icon to hide, right-click to focus / duplicate / delete |
| Center: 3D views | Top / front / right + perspective, drawn with SceneKit (GPU), light even with hundreds of thousands of polygons |
| Right: inspector | **Node**: name, position, rotation, scale, materials per part, lights and cameras (with numeric direction) / **Material**: base color, opacity, metalness, roughness, emission, MASK/BLEND, glass, clearcoat, double-sided, textures / **Info** |

- **Save** overwrites (with confirmation) or "Save As" `.glb` / `.gltf` (+ `.bin`); data the editor does not edit (skins, etc.) is kept
- **Add**: basic shapes (cube, sphere, cylinder, cone, torus, plane), lights, cameras (viewpoints)
- **Free-form deformation (FFD)**: wrap a mesh in a lattice of control points (2×2×2 to 5×5×5) and drag them; presets twist / taper / flare / bend / bulge / pinch
- **Timeline**: insert key (I), delete, drag keys, auto key, play (Space), multiple animations per file

## Renderer choice

| Renderer | Content |
|---|---|
| CPU path tracing | Every shape computed analytically (most accurate) |
| GPU (Metal) path tracing | Every shape converted to triangles and traced on the GPU: reflection, refraction, shadows, sky, fog, glTF materials, textures, normal maps, cutouts |
| GPU fast preview (SceneKit) | Rasterized draft, instant per frame; shadow maps and floor reflections |

- **Denoise**: an edge-preserving À-Trous filter guided by color, normals, albedo and depth; 16–32 samples per pixel are often enough
- **Adaptive sampling**: settled pixels stop early (minimum 16 samples)
- If the GPU cannot be prepared, the reason is logged and the CPU is used automatically
- Intel Macs: textures use managed storage and older GPUs get rounded-up thread groups

## Animation: JSON style ⇔ glTF style

The scene (shapes, materials, lights) and the animation (motion) can be handled separately; motion can be created in both styles and saved / loaded in both formats.

| | Scene editor | glTF editor |
|---|---|---|
| Motion data | Keyframes for objects, camera and lights (Euler angles in degrees) | Standard glTF animations (quaternions) |
| Several clips | One | Switch between / create several |

- **Motion-only files**: `.anim.json` (JSON style, keeps Euler keys) or `.glb` / `.gltf` (glTF style, named empty nodes). Loading applies the motion to objects / nodes **with the same names**, so a motion can be reused in another scene (e.g. `example_scenes/showcase_motion.anim.json` → `showcase_scene.json`)
- **Export**: MP4 / PNG sequence / GIF frames, and **animated glTF (GLB)** with shapes (spheres, SDFs and voxels triangulated), materials (approximated as PBR), lights, camera and motion
- glTF animations play in all three renderers

## Automatic camera work

From "Generate dynamic camera work" in the main window, or the "Motion" menu of both editors:

| Kind | Motion |
|---|---|
| Camera orbits / objects spin | The original two |
| Orbit + spinning objects | Both combined |
| Dynamic | Orbit with changing speed, rise & fall and two push-ins, plus spinning objects |
| Rising spiral | 1.5 turns from a low angle looking up to a high angle looking down |
| Fly-by | Approaches from far away and passes close by |
| Surprise me | A different random path each time, smoothed with a Catmull-Rom curve |
| Full sphere 360° / loop + orbit | For scenes without a floor: passes directly over and under; the camera's up vector is keyed so the view never flips (the floor is hidden if present) |

- Motion added in the main window is remembered and reapplied when the same file is reloaded
- "Edit motion in the Scene Editor" loads the current scene with its generated motion into the scene editor (keys every 0.5 s with curve interpolation)

## Space battle scene

"Generate Space Battle Scene" (main window) or the scene editor's "Motion" menu writes `space_battle.json` and five ship models (`ships/*.glb`) into a folder and opens them. A sample is in `example_scenes/space_battle/`.
- Defenders (dark grey + red lights): a fortress planet, three hammerhead carriers and 24 delta-wing fighters that orbit their carriers and then launch to intercept
- Attackers (white + orange + cyan lights): three ring cruisers and 16 forward-swept-wing fighters weaving towards the fortress; fighters bank into turns
- Laser bolts, kills with explosions, a star field, and four camera cuts (wide shot → chase cam behind an attacker → over the shoulder of a defender → sweep under a cruiser revealing the fortress)
- All designs are original to this app

## Other notes
- Saving in the editors asks before overwriting; the main window's **Reload (⌘R)** re-reads the current scene
- Playback in the main window uses SceneKit frame by frame (no noise flicker); stopping re-renders the frame with the selected renderer
- The UI is available in Japanese and English (🌐 menu or Settings ⌘,; restart to apply)
