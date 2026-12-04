import Foundation
import AppKit
import simd

// =====================================================================
// SceneExporter.swift — JSON シーンを「動き付き glTF (.glb / .gltf)」に書き出す
// ---------------------------------------------------------------------
// 【しくみ】
//   ・形      … GPU 用と同じ「三角形に変換したローカル座標の形」(SceneBaker.localMesh) を使う
//               球・箱・SDF・ボクセルなども三角形にして書き出す
//   ・位置など … 物体の transform (0 秒) をノードの translation / rotation / scale に
//   ・材質    … このレンダラの材質を glTF の PBR (metallic-roughness) に近い値へ置き換える
//               ガラス = KHR_materials_transmission, 発光 = emissive (+ KHR_materials_emissive_strength)
//   ・光源    … KHR_lights_punctual (環境光は glTF に無いので省略)
//   ・カメラ  … perspective カメラ (名前 "camera")
//   ・動き    … AnimClip.from(scene:) で取り出したキーフレームを animations に
//               (カメラの注視点は回転に変換)
//   書き出した glTF は glTF エディタや Blender などでそのまま開けます。
// =====================================================================

enum SceneExporter {

    struct Report {
        var objects = 0
        var skipped: [String] = []
        var animatedTargets = 0
        var notes: [String] = []
    }

    static func export(loader: SceneLoader, to url: URL) throws -> Report {
        var report = Report()
        let scene = loader.sceneFile
        let baker = SceneBaker(loader: loader)
        let doc = GLTFDocument()
        var materialIndex: [ObjectIdentifier: Int] = [:]
        // シーンの材質名 ↔ 材質 (設定値を参照するため)
        var configOf: [ObjectIdentifier: MaterialConfig] = [:]
        for (name, cfg) in scene.materials {
            if let m = loader.material(named: name) { configOf[ObjectIdentifier(m)] = cfg }
        }

        func gltfMaterial(_ m: Material) -> Int {
            let id = ObjectIdentifier(m)
            if let k = materialIndex[id] { return k }
            let dict = convert(m, config: configOf[id], basePath: loader.basePath, doc: doc)
            var mats = doc.materials
            mats.append(dict)
            doc.setArray("materials", mats)
            materialIndex[id] = mats.count - 1
            return mats.count - 1
        }

        // 1) 物体
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        var planes: [Int] = []
        for (i, o) in scene.objects.enumerated() where o.visible != false {
            let name = AnimClip.objectName(o, i)
            if o.type == "plane" { planes.append(i); continue }
            guard let m = baker.localMesh(i), m.triangleCount > 0 else { report.skipped.append(name); continue }
            if loader.isTimeVarying(i) { report.notes.append(loc("\(name): glTF 内の部品の動きは 0 秒の形で書き出しました")) }
            let isGLTF = o.mesh.map { MeshBuilder.isGLTF($0) } ?? false
            let mesh = addMesh(doc, name: name, m, flipV: !isGLTF, material: gltfMaterial)
            let tr = AnimEval.transform(of: o, at: 0)
            let ni = doc.addNode(name: name, mesh: mesh, translation: tr.position, parent: nil)
            var trs = GLTFDocument.TRS()
            trs.t = tr.position
            trs.r = EulerYXZ.quat(degrees: tr.rotation)
            trs.s = tr.scale
            doc.setTRS(ni, trs)
            report.objects += 1
            let t = SceneBaker.floatMatrix(tr.matrix)
            for p in m.positions.prefix(20000) {
                let q = t * SIMD4(p.x, p.y, p.z, 1)
                lo = pointwiseMin(lo, SIMD3(q.x, q.y, q.z)); hi = pointwiseMax(hi, SIMD3(q.x, q.y, q.z))
            }
        }
        // 2) 無限平面は、物体全体の 20 倍の大きさの板にする
        let size = lo.x <= hi.x ? max(simd_length(hi - lo), 1) * 20 : 40
        for i in planes {
            let o = scene.objects[i]
            let name = AnimClip.objectName(o, i)
            guard let mat = loader.material(named: o.material) else { continue }
            let q = baker.planeMesh(o, at: 0, extent: size)
            var b = BakedMesh()
            b.positions = q.positions; b.normals = q.normals; b.indices = q.indices
            // 板の UV は 1 マス = 1 単位になるよう広げる (チェッカー等のテクスチャを繰り返すため)
            b.uvs = q.positions.map { SIMD2($0.x, -$0.z) }
            b.materials = [mat]
            b.triMaterial = [UInt16](repeating: 0, count: b.triangleCount)
            let mesh = addMesh(doc, name: name, b, flipV: false, material: gltfMaterial)
            _ = doc.addNode(name: name, mesh: mesh, translation: .zero, parent: nil)
            report.objects += 1
            report.notes.append(loc("\(name): 無限平面は \(Int(size)) 単位の板として書き出しました"))
        }

        // 3) 光源
        var lightsJ: [[String: Any]] = []
        for (i, l) in scene.lights.enumerated() {
            guard l.type != "ambient" else { report.notes.append(loc("環境光は glTF に無いため省略しました")); continue }
            let type = l.type == "spot" ? "spot" : ((l.type == "directional" || l.type == "sun") ? "directional" : "point")
            var lj: [String: Any] = ["type": type, "name": "light\(i)", "intensity": l.intensity,
                                     "color": Array(l.color.prefix(3))]
            if type == "spot" {
                let outer = min(Double.pi / 2, (l.spotAngle ?? 30) * .pi / 180)
                lj["spot"] = ["innerConeAngle": outer * 0.7, "outerConeAngle": outer]
            }
            lightsJ.append(lj)
            let pos = AnimEval.lightPosition(of: l, at: 0) ?? Vec3(0, 5, 0)
            var fwd = l.dirVec ?? Vec3(0, -1, 0)
            if l.type == "directional" || l.type == "sun" { fwd = l.dirVec ?? Vec3(0, -1, 0) }
            if fwd.lengthSquared < 1e-12 { fwd = Vec3(0, -1, 0) }
            let ni = doc.addNode(name: "light\(i)", mesh: nil, translation: pos, parent: nil)
            let lightIndex = lightsJ.count - 1
            let q = GLTFDocument.lookRotation(forward: fwd)
            doc.updateNode(ni) { n in
                n["extensions"] = ["KHR_lights_punctual": ["light": lightIndex]]
                n["rotation"] = [q.imag.x, q.imag.y, q.imag.z, q.real]
            }
        }
        if !lightsJ.isEmpty {
            var ext = GLTFDocument.dict(doc.json["extensions"]) ?? [:]
            ext["KHR_lights_punctual"] = ["lights": lightsJ]
            doc.json["extensions"] = ext
            doc.addExtensionUsed("KHR_lights_punctual", required: false)
        }

        // 4) カメラ
        let cam = AnimEval.cameraPose(of: scene.camera, at: 0)
        let ci = doc.addCamera(eye: cam.pos, target: cam.target, yfovDegrees: scene.camera.fov)
        doc.renameNode(ci, "camera")
        doc.updateCamera(0) { c in
            c["name"] = "camera"
            let aspect = Double(scene.settings.width) / Double(max(scene.settings.height, 1))
            c["perspective"] = ["yfov": scene.camera.fov * .pi / 180, "znear": 0.01, "aspectRatio": aspect]
        }

        // 5) 動き
        let clip = AnimClip.from(scene: scene)
        if !clip.isEmpty {
            var c = clip
            c.name = url.deletingPathExtension().lastPathComponent
            let r = c.write(to: doc, replace: nil)
            report.animatedTargets = r.applied
            if !r.missing.isEmpty { report.notes.append(loc("動きの対象が見つかりません: ") + r.missing.joined(separator: ", ")) }
        }
        try doc.save(to: url)
        return report
    }

    // MARK: - 形 (材質ごとにプリミティブを分ける)
    private static func addMesh(_ doc: GLTFDocument, name: String, _ m: BakedMesh, flipV: Bool,
                                material: (Material) -> Int) -> Int {
        let normals = m.normals.count == m.positions.count ? m.normals
            : GLTFPrimitives.smoothNormals(positions: m.positions, indices: m.indices)
        var uvs = m.uvs.count == m.positions.count ? m.uvs : [SIMD2<Float>](repeating: .zero, count: m.positions.count)
        if flipV { uvs = uvs.map { SIMD2($0.x, 1 - $0.y) } }       // このレンダラの画像は v が上向き、glTF は下向き
        var groups: [Int: [UInt32]] = [:]
        for t in 0..<m.triangleCount {
            let k = t < m.triMaterial.count ? Int(m.triMaterial[t]) : 0
            groups[k, default: []] += [m.indices[3 * t], m.indices[3 * t + 1], m.indices[3 * t + 2]]
        }
        var uvBytes = Data(capacity: uvs.count * 8)
        for p in uvs { for c in [p.x, p.y] { var f = c.bitPattern.littleEndian; withUnsafeBytes(of: &f) { uvBytes.append(contentsOf: $0) } } }
        var streams: [GLTFDocument.Stream] = [
            .init(bytes: GLTFDocument.floatBytes(m.positions), count: m.positions.count, type: "VEC3", comps: 3,
                  componentType: 5126, target: 34962, minMax: GLTFDocument.minMax(m.positions)),
            .init(bytes: GLTFDocument.floatBytes(normals), count: normals.count, type: "VEC3", comps: 3,
                  componentType: 5126, target: 34962, minMax: nil),
            .init(bytes: uvBytes, count: uvs.count, type: "VEC2", comps: 2, componentType: 5126, target: 34962, minMax: nil),
        ]
        let keys = groups.keys.sorted()
        for k in keys {
            var d = Data(capacity: groups[k]!.count * 4)
            for i in groups[k]! { var x = i.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
            streams.append(.init(bytes: d, count: groups[k]!.count, type: "SCALAR", comps: 1,
                                 componentType: 5125, target: 34963, minMax: nil))
        }
        let acc = doc.addStreams(streams)
        var prims: [[String: Any]] = []
        for (n, k) in keys.enumerated() {
            var p: [String: Any] = ["attributes": ["POSITION": acc[0], "NORMAL": acc[1], "TEXCOORD_0": acc[2]],
                                    "indices": acc[3 + n], "mode": 4]
            if m.materials.indices.contains(k) { p["material"] = material(m.materials[k]) }
            prims.append(p)
        }
        var ms = doc.meshes
        ms.append(["name": name, "primitives": prims])
        doc.setArray("meshes", ms)
        return ms.count - 1
    }

    // MARK: - 材質の置き換え (近似)
    private static func convert(_ m: Material, config: MaterialConfig?, basePath: String, doc: GLTFDocument) -> [String: Any] {
        var out: [String: Any] = [:]
        var pbr: [String: Any] = [:]
        var ext: [String: Any] = [:]
        func rgba(_ v: Vec3, _ a: Double = 1) -> [Double] { [v.x, v.y, v.z, a].map { min(max($0, 0), 1) } }

        if let g = m as? GLTFMaterial {
            out["name"] = g.name
            pbr["baseColorFactor"] = [g.baseColor.x, g.baseColor.y, g.baseColor.z, g.baseColor.w]
            pbr["metallicFactor"] = g.metallic
            pbr["roughnessFactor"] = g.roughness
            if let t = g.baseTex, let ti = addTexture(doc, t.texture) { pbr["baseColorTexture"] = ["index": ti] }
            if let t = g.mrTex, let ti = addTexture(doc, t.texture) { pbr["metallicRoughnessTexture"] = ["index": ti] }
            if let t = g.normalTex, let ti = addTexture(doc, t.texture) { out["normalTexture"] = ["index": ti, "scale": g.normalScale] as [String: Any] }
            if let t = g.emissiveTex, let ti = addTexture(doc, t.texture) { out["emissiveTexture"] = ["index": ti] }
            setEmissive(g.emissive, &out, &ext)
            if g.alphaMode == 1 { out["alphaMode"] = "MASK"; out["alphaCutoff"] = g.alphaCutoff }
            if g.alphaMode == 2 { out["alphaMode"] = "BLEND" }
            if g.transmission > 0 { ext["KHR_materials_transmission"] = ["transmissionFactor": g.transmission] }
            if abs(g.ior - 1.5) > 1e-6 { ext["KHR_materials_ior"] = ["ior": g.ior] }
            if g.clearcoat > 0 {
                ext["KHR_materials_clearcoat"] = ["clearcoatFactor": g.clearcoat, "clearcoatRoughnessFactor": g.clearcoatRoughness]
            }
        } else if let c = config {
            var base = c.albedoVec
            if let cb = c.checkerboard {                           // 市松・格子は 2 色の平均で近似
                let a = Vec3(cb.colorA[0], cb.colorA[1], cb.colorA[2]), b = Vec3(cb.colorB[0], cb.colorB[1], cb.colorB[2])
                base = cb.gridColor != nil ? a : (a + b) * 0.5
            }
            pbr["baseColorFactor"] = rgba(base, 1 - (c.transparency ?? 0) * (c.type == "glass" ? 0 : 1))
            switch c.type {
            case "metal", "mirror":
                pbr["metallicFactor"] = 1.0
                pbr["roughnessFactor"] = c.fuzz ?? c.roughness ?? 0.05
            case "glass", "dielectric":
                pbr["metallicFactor"] = 0.0
                pbr["roughnessFactor"] = c.roughness ?? 0.0
                ext["KHR_materials_transmission"] = ["transmissionFactor": 1.0]
                ext["KHR_materials_ior"] = ["ior": c.ior ?? 1.5]
            case "emissive", "light":
                pbr["metallicFactor"] = 0.0
                pbr["roughnessFactor"] = 1.0
                setEmissive(c.emissionVec * (c.emissionStrength ?? 1), &out, &ext)
            case "phong":
                pbr["metallicFactor"] = 0.0
                // 鏡面の鋭さ (shininess) → 粗さ。映り込み (reflectivity) が強いほどつるつるに
                let sh = c.shininess ?? 32
                var r = sqrt(2 / (sh + 2))
                if let rf = c.reflectivity, rf > 0 { r *= max(0.1, 1 - rf) }
                pbr["roughnessFactor"] = min(max(r, 0.02), 1)
            case "pbr":
                pbr["metallicFactor"] = c.metallic ?? 0
                pbr["roughnessFactor"] = c.roughness ?? 0.5
            default:
                pbr["metallicFactor"] = 0.0
                pbr["roughnessFactor"] = c.roughness ?? 1.0
            }
            if let e = c.emission, c.type != "emissive", c.type != "light" {
                setEmissive(Vec3(e[0], e[1], e[2]) * (c.emissionStrength ?? 1), &out, &ext)
            }
            if (c.transparency ?? 0) > 0, c.type != "glass" { out["alphaMode"] = "BLEND" }
            if let t = c.texture {
                let path = (t.file as NSString).expandingTildeInPath
                let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL(fileURLWithPath: basePath).appendingPathComponent(path)
                if let ti = try? doc.addTexture(fromFile: url) {
                    var info: [String: Any] = ["index": ti]
                    if let s = t.uvScale, s.count >= 2, s[0] != 1 || s[1] != 1 {
                        info["extensions"] = ["KHR_texture_transform": ["scale": [s[0], s[1]]]]
                        doc.addExtensionUsed("KHR_texture_transform", required: false)
                    }
                    pbr["baseColorTexture"] = info
                    pbr["baseColorFactor"] = [1.0, 1.0, 1.0, 1.0]
                }
            }
        } else {
            pbr["baseColorFactor"] = [0.7, 0.7, 0.7, 1.0]
            pbr["metallicFactor"] = 0.0
            pbr["roughnessFactor"] = 0.8
        }
        out["pbrMetallicRoughness"] = pbr
        if !ext.isEmpty {
            out["extensions"] = ext
            for k in ext.keys { doc.addExtensionUsed(k, required: false) }
        }
        return out
    }

    /// 発光色: glTF の emissiveFactor は 0〜1 なので、1 を超える分は emissive_strength で表す
    private static func setEmissive(_ e: Vec3, _ out: inout [String: Any], _ ext: inout [String: Any]) {
        let mx = max(e.x, max(e.y, e.z))
        guard mx > 0 else { return }
        if mx > 1 {
            out["emissiveFactor"] = [e.x / mx, e.y / mx, e.z / mx]
            ext["KHR_materials_emissive_strength"] = ["emissiveStrength": mx]
        } else {
            out["emissiveFactor"] = [e.x, e.y, e.z]
        }
    }

    /// 展開済みの画像 (RGBA, sRGB) を PNG にして埋め込む
    private static func addTexture(_ doc: GLTFDocument, _ t: RGBATexture) -> Int? {
        guard let png = pngData(t) else { return nil }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rt_export_\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do { try png.write(to: tmp); return try doc.addTexture(fromFile: tmp) } catch { return nil }
    }

    static func pngData(_ t: RGBATexture) -> Data? {
        guard t.width > 0, t.height > 0, t.px.count >= t.width * t.height * 4 else { return nil }
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(t.px) as CFData),
              let img = CGImage(width: t.width, height: t.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                bytesPerRow: t.width * 4, space: cs,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
    }
}
