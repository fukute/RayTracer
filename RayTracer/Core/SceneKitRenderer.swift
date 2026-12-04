import Foundation
import SceneKit
import Metal
import AppKit
import simd

// =====================================================================
// SceneKitRenderer.swift  — GPU 高速プレビュー (ゲームと同じ「ラスタライズ」で描く)
// ---------------------------------------------------------------------
// 【学習ポイント】レイトレーシング と ラスタライズ の違い
//   レイトレーシング … 画素ごとに光線を飛ばし、反射・屈折・影を物理的にたどる (正確だが重い)
//   ラスタライズ     … 三角形を画面に「塗っていく」。影は影用の画像 (シャドウマップ)、
//                      映り込みは床の鏡像や周りの空の画像で近似する (速いが近似)
//   SceneKit は後者で、1 フレームを数ミリ秒で描けます。動きの確認や下書きの動画に向いています。
//
//   形は SceneBaker が作った三角形を使い、物体ごとに SCNNode にします。
//   フレームごとに作り直すのは「位置・回転・拡大」「光源」「カメラ」だけなので速い。
// =====================================================================

@MainActor
final class SceneKitFrameRenderer {
    private let loader: SceneLoader
    private let baker: SceneBaker
    private var scene: SCNScene?
    private var renderer: SCNRenderer?
    private let cameraNode = SCNNode()
    private var objectNodes: [Int: SCNNode] = [:]
    private var lightNodes: [Int: SCNNode] = [:]
    private var materialCache: [ObjectIdentifier: SCNMaterial] = [:]
    private var sceneCenter = SIMD3<Float>(0, 0, 0)
    private var sceneRadius: Float = 5

    nonisolated init(loader: SceneLoader, baker: SceneBaker) {
        self.loader = loader
        self.baker = baker
    }

    // MARK: - 1 フレームを描く
    func render(time: Double, width W: Int, height H: Int) -> NSImage? {
        if scene == nil { build() }
        guard let scene = scene, let renderer = renderer else { return nil }
        update(time: time, aspect: Double(W) / Double(H))
        renderer.scene = scene
        renderer.pointOfView = cameraNode
        return renderer.snapshot(atTime: time, with: CGSize(width: W, height: H), antialiasingMode: .multisampling4X)
    }

    // MARK: - シーンを組み立てる (最初の 1 回だけ)
    private func build() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let sc = SCNScene()
        let objs = loader.sceneFile.objects

        // 物体
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for (i, o) in objs.enumerated() where o.visible != false && o.type != "plane" {
            guard let m = baker.localMesh(i), m.triangleCount > 0 else { continue }
            let node = SCNNode(geometry: geometry(m))
            node.castsShadow = true
            sc.rootNode.addChildNode(node)
            objectNodes[i] = node
            let t = SceneBaker.floatMatrix(AnimEval.transform(of: o, at: 0).matrix)
            for p in m.positions.prefix(5000) {
                let q = t * SIMD4(p.x, p.y, p.z, 1)
                lo = pointwiseMin(lo, SIMD3(q.x, q.y, q.z)); hi = pointwiseMax(hi, SIMD3(q.x, q.y, q.z))
            }
        }
        if lo.x <= hi.x {
            sceneCenter = (lo + hi) / 2
            sceneRadius = max(simd_length(hi - lo) / 2, 0.5)
        }

        // 床 (無限平面) は、映り込みのできる SCNFloor にする
        for o in objs where o.visible != false && o.type == "plane" {
            let f = SCNFloor()
            let L = CGFloat(sceneRadius * 400)
            f.width = L; f.length = L
            let mat = material(loader.material(named: o.material), floorSize: Float(L))
            f.materials = [mat]
            if let p = loader.material(named: o.material) as? PhongMaterial { f.reflectivity = CGFloat(min(0.6, p.reflectivity * 1.5)) }
            else if loader.material(named: o.material) is MetalMaterial { f.reflectivity = 0.8 }
            else { f.reflectivity = 0 }
            f.reflectionFalloffEnd = CGFloat(sceneRadius * 3)
            let n = SCNNode(geometry: f)
            let pos = AnimEval.transform(of: o, at: 0).position
            n.simdPosition = SIMD3(Float(pos.x), Float(pos.y), Float(pos.z))
            sc.rootNode.addChildNode(n)
        }

        // 光源
        for (i, l) in loader.sceneFile.lights.enumerated() {
            let light = SCNLight()
            let c = l.color
            light.color = NSColor(srgbRed: CGFloat(srgb(c[0])), green: CGFloat(srgb(c.count > 1 ? c[1] : 1)),
                                  blue: CGFloat(srgb(c.count > 2 ? c[2] : 1)), alpha: 1)
            switch l.type {
            case "ambient":
                light.type = .ambient
                light.intensity = CGFloat(l.intensity * 1000)
            case "directional", "sun":
                light.type = .directional
                light.intensity = CGFloat(l.intensity * 1000)
                light.castsShadow = l.castShadows ?? true
                light.automaticallyAdjustsShadowProjection = true
                light.shadowMapSize = CGSize(width: 4096, height: 4096)
                light.shadowSampleCount = 16
                light.shadowRadius = 3
                light.shadowColor = NSColor(white: 0, alpha: 0.6)
            case "spot":
                light.type = .spot
                light.intensity = CGFloat(l.intensity * 1000)
                light.spotInnerAngle = CGFloat((l.spotAngle ?? 30) * 2)
                light.spotOuterAngle = CGFloat(((l.spotAngle ?? 30) + (l.spotFalloff ?? 10)) * 2)
                light.castsShadow = l.castShadows ?? true
                light.attenuationFalloffExponent = 2
            default:                                        // 点光源・面光源
                light.type = .omni
                light.intensity = CGFloat(l.intensity * 1000)
                light.attenuationFalloffExponent = 2
                light.castsShadow = l.castShadows ?? true
            }
            let n = SCNNode()
            n.light = light
            sc.rootNode.addChildNode(n)
            lightNodes[i] = n
        }

        // 空 (グラデーション画像を背景と周りの映り込みに使う) とフォグ
        let sky = skyImage()
        sc.background.contents = sky
        sc.lightingEnvironment.contents = sky
        sc.lightingEnvironment.intensity = CGFloat(loader.skybox?.lightScale ?? 1)
        if let d = loader.skybox?.fogDensity, d > 0 {
            sc.fogStartDistance = 0
            sc.fogEndDistance = CGFloat(3 / d)
            sc.fogDensityExponent = 1
            let b = loader.skybox?.bottomColorVec ?? Vec3(0.9, 0.9, 1)
            sc.fogColor = NSColor(srgbRed: CGFloat(srgb(b.x)), green: CGFloat(srgb(b.y)), blue: CGFloat(srgb(b.z)), alpha: 1)
        }

        let cam = SCNCamera()
        cam.wantsHDR = true
        cam.zNear = Double(sceneRadius * 0.001)
        cam.zFar = Double(sceneRadius * 1000)
        cameraNode.camera = cam
        sc.rootNode.addChildNode(cameraNode)

        scene = sc
        let r = SCNRenderer(device: device, options: nil)
        r.autoenablesDefaultLighting = loader.sceneFile.lights.isEmpty
        renderer = r
    }

    // MARK: - フレームごとの更新 (位置・光源・カメラ)
    private func update(time: Double, aspect: Double) {
        let objs = loader.sceneFile.objects
        for (i, n) in objectNodes where objs.indices.contains(i) {
            n.simdTransform = SceneBaker.floatMatrix(AnimEval.transform(of: objs[i], at: time).matrix)
            // glTF のアニメーション (関節・部品の動き) は、その時刻のポーズの形に差し替える
            if loader.isTimeVarying(i), let m = baker.localMesh(i, time: time), m.triangleCount > 0 {
                n.geometry = geometry(m)
            }
        }
        for (i, n) in lightNodes {
            let l = loader.sceneFile.lights[i]
            if let p = AnimEval.lightPosition(of: l, at: time) { n.simdPosition = SIMD3(Float(p.x), Float(p.y), Float(p.z)) }
            if let d = l.direction, d.count >= 3, l.type == "directional" || l.type == "sun" || l.type == "spot" {
                let dir = simd_normalize(SIMD3<Float>(Float(d[0]), Float(d[1]), Float(d[2])))
                if l.type != "spot" { n.simdPosition = sceneCenter - dir * sceneRadius * 3 }
                n.simdLook(at: n.simdPosition + dir, up: abs(dir.y) > 0.99 ? SIMD3(0, 0, 1) : SIMD3(0, 1, 0),
                           localFront: SIMD3(0, 0, -1))
            }
        }
        let cfg = loader.sceneFile.camera
        let pose = AnimEval.cameraPose(of: cfg, at: time)
        cameraNode.simdPosition = SIMD3(Float(pose.pos.x), Float(pose.pos.y), Float(pose.pos.z))
        cameraNode.simdLook(at: SIMD3(Float(pose.target.x), Float(pose.target.y), Float(pose.target.z)),
                            up: { let u = AnimEval.cameraUp(of: cfg, at: time); return SIMD3(Float(u.x), Float(u.y), Float(u.z)) }(),
                            localFront: SIMD3(0, 0, -1))
        cameraNode.camera?.fieldOfView = CGFloat(cfg.fov)              // 縦の画角 (CPU 版と同じ)
        cameraNode.camera?.projectionDirection = .vertical
    }

    // MARK: - 形と材質
    private func geometry(_ m: BakedMesh) -> SCNGeometry {
        let pos = m.positions, nrm = m.normals.count == m.positions.count ? m.normals : GLTFPrimitives.smoothNormals(positions: m.positions, indices: m.indices)
        var sources = [
            SCNGeometrySource(data: pos.withUnsafeBytes { Data($0) }, semantic: .vertex, vectorCount: pos.count,
                              usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                              dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride),
            SCNGeometrySource(data: nrm.withUnsafeBytes { Data($0) }, semantic: .normal, vectorCount: nrm.count,
                              usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                              dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride),
        ]
        if m.uvs.count == pos.count {
            sources.append(SCNGeometrySource(data: m.uvs.withUnsafeBytes { Data($0) }, semantic: .texcoord,
                                             vectorCount: m.uvs.count, usesFloatComponents: true, componentsPerVector: 2,
                                             bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD2<Float>>.stride))
        }
        // 材質ごとに三角形をまとめて「要素」にする (1 つの形に複数の材質)
        var groups: [Int: [UInt32]] = [:]
        for t in 0..<m.triangleCount {
            let k = t < m.triMaterial.count ? Int(m.triMaterial[t]) : 0
            groups[k, default: []] += [m.indices[3 * t], m.indices[3 * t + 1], m.indices[3 * t + 2]]
        }
        var elements: [SCNGeometryElement] = []
        var mats: [SCNMaterial] = []
        for k in groups.keys.sorted() {
            let idx = groups[k]!
            elements.append(SCNGeometryElement(data: idx.withUnsafeBytes { Data($0) }, primitiveType: .triangles,
                                               primitiveCount: idx.count / 3, bytesPerIndex: 4))
            mats.append(material(m.materials.indices.contains(k) ? m.materials[k] : nil, floorSize: nil))
        }
        let g = SCNGeometry(sources: sources, elements: elements)
        g.materials = mats
        return g
    }

    private func srgb(_ x: Double) -> Double { GLTFEditorColor.toSRGB(x) }
    private func color(_ v: Vec3, alpha: Double = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(srgb(v.x)), green: CGFloat(srgb(v.y)), blue: CGFloat(srgb(v.z)), alpha: CGFloat(alpha))
    }

    /// このレンダラの材質を SceneKit の物理ベース材質に置き換える (近似)
    private func material(_ m: Material?, floorSize: Float?) -> SCNMaterial {
        if floorSize == nil, let m = m, let c = materialCache[ObjectIdentifier(m)] { return c }
        let s = SCNMaterial()
        s.lightingModel = .physicallyBased
        s.metalness.contents = NSColor(white: 0, alpha: 1)
        s.roughness.contents = NSColor(white: 0.7, alpha: 1)
        func applyTexture(_ t: Texture) {
            if let im = t as? ImageTexture, let img = cgImage(im) {
                s.diffuse.contents = img
                s.diffuse.wrapS = .repeat; s.diffuse.wrapT = .repeat
                s.diffuse.contentsTransform = SCNMatrix4MakeScale(CGFloat(im.uvScale.x), CGFloat(im.uvScale.y), 1)
            } else if let gr = t as? GridTexture {
                s.diffuse.contents = gridImage(base: gr.base, line: gr.line, lineFraction: gr.width / gr.spacing)
                s.diffuse.wrapS = .repeat; s.diffuse.wrapT = .repeat
                let k = CGFloat((floorSize ?? 1) / Float(gr.spacing))
                s.diffuse.contentsTransform = SCNMatrix4MakeScale(k, k, 1)
            } else if let ch = t as? CheckerTexture {
                let a = ch.a.sample(u: 0, v: 0, point: .zero), b = ch.b.sample(u: 0, v: 0, point: .zero)
                s.diffuse.contents = checkerImage(a: a, b: b)
                s.diffuse.wrapS = .repeat; s.diffuse.wrapT = .repeat
                let period = 2 * Double.pi / ch.scale                         // 市松 2 マス分の長さ
                let k = CGFloat(Double(floorSize ?? 1) / period)
                s.diffuse.contentsTransform = SCNMatrix4MakeScale(k, k, 1)
            } else {
                s.diffuse.contents = color(t.sample(u: 0.5, v: 0.5, point: .zero))
            }
        }
        guard let m = m else {
            s.diffuse.contents = NSColor(white: 0.7, alpha: 1)
            return s
        }
        switch m {
        case let d as DiffuseMaterial:
            applyTexture(d.texture); s.roughness.contents = NSColor(white: 0.95, alpha: 1)
        case let p as PhongMaterial:
            applyTexture(p.diffuse)
            let rough = (2 / (p.shininess + 2)).squareRoot()
            s.roughness.contents = NSColor(white: CGFloat(min(1, max(0.05, rough))), alpha: 1)
        case let mt as MetalMaterial:
            applyTexture(mt.texture)
            s.metalness.contents = NSColor(white: 1, alpha: 1)
            s.roughness.contents = NSColor(white: CGFloat(max(0.02, mt.fuzz)), alpha: 1)
        case let gl as DielectricMaterial:
            s.diffuse.contents = color(gl.color)
            s.roughness.contents = NSColor(white: 0.02, alpha: 1)
            s.transparency = 0.25
            s.transparencyMode = .dualLayer
            s.fresnelExponent = 2
        case let e as EmissiveMaterial:
            s.lightingModel = .constant
            s.diffuse.contents = color(e.texture.sample(u: 0.5, v: 0.5, point: .zero) * e.strength)
            s.emission.contents = s.diffuse.contents
        case let pb as PBRMaterial:
            applyTexture(pb.albedoTex)
            s.metalness.contents = NSColor(white: CGFloat(pb.metallic), alpha: 1)
            s.roughness.contents = NSColor(white: CGFloat(pb.roughnessTex.sample(u: 0, v: 0, point: .zero).x), alpha: 1)
        case let g as GLTFMaterial:
            let f = color(Vec3(g.baseColor.x, g.baseColor.y, g.baseColor.z), alpha: g.baseColor.w)
            if let b = g.baseTex, let img = cgImage(b.texture) {
                s.diffuse.contents = img; s.multiply.contents = f
            } else {
                s.diffuse.contents = f
            }
            if let mr = g.mrTex, let img = cgImage(mr.texture) {
                s.metalness.contents = img; s.metalness.textureComponents = .blue; s.metalness.intensity = CGFloat(g.metallic)
                s.roughness.contents = img; s.roughness.textureComponents = .green; s.roughness.intensity = CGFloat(g.roughness)
            } else {
                s.metalness.contents = NSColor(white: CGFloat(g.metallic), alpha: 1)
                s.roughness.contents = NSColor(white: CGFloat(g.roughness), alpha: 1)
            }
            if let n = g.normalTex, let img = cgImage(n.texture) { s.normal.contents = img; s.normal.intensity = CGFloat(g.normalScale) }
            if g.emissive != .zero {
                if let e = g.emissiveTex, let img = cgImage(e.texture) { s.emission.contents = img }
                else { s.emission.contents = color(g.emissive) }
            }
            if g.transmission > 0 { s.transparency = CGFloat(1 - g.transmission * 0.7); s.transparencyMode = .dualLayer }
            else if g.alphaMode != 0 { s.transparencyMode = .aOne }
            if g.clearcoat > 0 { s.clearCoat.contents = NSColor(white: CGFloat(g.clearcoat), alpha: 1) }
        default:
            s.diffuse.contents = color(m.albedo(u: 0.5, v: 0.5, point: .zero))
        }
        if floorSize == nil { materialCache[ObjectIdentifier(m)] = s }
        return s
    }

    // MARK: - 画像の生成
    private func makeImage(width w: Int, height h: Int, _ px: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) -> CGImage? {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let c = px(x, y), o = (y * w + x) * 4
            bytes[o] = c.0; bytes[o + 1] = c.1; bytes[o + 2] = c.2; bytes[o + 3] = c.3
        }}
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private func byte(_ x: Double) -> UInt8 { UInt8(min(255, max(0, srgb(x) * 255))) }

    private func cgImage(_ t: ImageTexture) -> CGImage? {
        guard !t.pixels.isEmpty else { return nil }
        // CPU 版の画像テクスチャは値をそのまま色に使う (sRGB 変換なし) ので、ここも変換しない
        return makeImage(width: t.width, height: t.height) { x, y in
            let c = t.pixels[y * t.width + x]
            return (UInt8(min(255, max(0, c.x * 255))), UInt8(min(255, max(0, c.y * 255))), UInt8(min(255, max(0, c.z * 255))), 255)
        }
    }

    private func cgImage(_ t: RGBATexture) -> CGImage? {
        makeImage(width: t.width, height: t.height) { x, y in
            let o = (y * t.width + x) * 4
            return (t.px[o], t.px[o + 1], t.px[o + 2], t.px[o + 3])
        }
    }

    private func gridImage(base: Vec3, line: Vec3, lineFraction: Double) -> CGImage? {
        let n = 256
        let lw = max(1, Int(Double(n) * lineFraction / 2))
        return makeImage(width: n, height: n) { x, y in
            let onLine = x < lw || x >= n - lw || y < lw || y >= n - lw
            let c = onLine ? line : base
            return (self.byte(c.x), self.byte(c.y), self.byte(c.z), 255)
        }
    }

    private func checkerImage(a: Vec3, b: Vec3) -> CGImage? {
        makeImage(width: 64, height: 64) { x, y in
            let c = ((x < 32) == (y < 32)) ? a : b
            return (self.byte(c.x), self.byte(c.y), self.byte(c.z), 255)
        }
    }

    /// 空のグラデーション (正距円筒図法: 上端 = 真上、下端 = 真下)
    private func skyImage() -> CGImage? {
        let w = 256, h = 128
        let sky = loader.skybox
        return makeImage(width: w, height: h) { _, y in
            let dirY = 1 - 2 * (Double(y) + 0.5) / Double(h)         // 上 +1 〜 下 -1
            var c: Vec3
            switch sky?.type {
            case "color": c = sky!.topColorVec
            case "gradient":
                let t = 0.5 * (dirY + 1)
                c = (1 - t) * sky!.bottomColorVec + t * sky!.topColorVec
            default:
                let t = 0.5 * (dirY + 1)
                c = (1 - t) * Vec3(1, 1, 1) + t * Vec3(0.5, 0.7, 1.0)
            }
            c = c * (sky?.intensity ?? 1)
            return (self.byte(c.x), self.byte(c.y), self.byte(c.z), 255)
        }
    }
}
