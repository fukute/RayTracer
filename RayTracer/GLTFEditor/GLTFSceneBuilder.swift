import Foundation
import SceneKit
import ImageIO
import simd

// =====================================================================
// GLTFSceneBuilder.swift  — glTF 文書から SceneKit のシーンを作る
// ---------------------------------------------------------------------
// 【学習ポイント】
//   エディタの画面表示は GPU で描く SceneKit に任せます (数十万ポリゴンでも滑らか)。
//   glTF のノード 1 つ = SCNNode 1 つ、プリミティブ 1 つ = 形 (SCNGeometry) 1 つ。
//   SCNNode の名前を "gltf:番号" にしておき、クリックで当たった形から親をたどって
//   どの glTF ノードかを調べます。
//
//   頂点データは Float の配列を、そのまま GPU 用のバッファ (SCNGeometrySource) に渡します。
//   形は「メッシュ番号・プリミティブ番号」ごとにキャッシュし、ノードの編集・元に戻す
//   などで木を作り直すときは、重い形の生成を省きます。
// =====================================================================

final class GLTFSceneBuilder {
    let scene = SCNScene()
    /// glTF のモデル全体をぶら下げる親
    let modelRoot = SCNNode()
    /// 床の格子 (モデルの大きさに合わせて作り直す)
    private var gridNode = SCNNode()
    /// 選択中ノードを囲む枠
    private let highlight = SCNNode()

    private(set) var nodeMap: [Int: SCNNode] = [:]
    private var geometryCache: [String: SCNGeometry] = [:]
    private var materialMap: [Int: SCNMaterial] = [:]
    private var imageCache: [Int: CGImage] = [:]
    private let defaultMaterial = SCNMaterial()

    /// クリック判定の対象にするかの印 (格子や枠を除くため)
    static let modelMask = 1 << 1

    /// エディタ表示用の太陽 (ファイルに光源があるときは消して、そちらで照らす)
    private let sun = SCNNode()

    /// 前の文書の形・材質・画像を全部捨てる (新規作成・別のファイルを開くとき)。
    /// 番号が同じだと古い形を使い回してしまうため、文書が変わったら必ず呼ぶ。
    func resetCaches() {
        geometryCache.removeAll()
        materialMap.removeAll()
        imageCache.removeAll()
    }

    init() {
        modelRoot.name = "modelRoot"
        scene.rootNode.addChildNode(modelRoot)
        scene.rootNode.addChildNode(gridNode)
        highlight.name = "highlight"

        // 光源: 太陽 + 周囲光 (エディタ表示用)
        sun.light = SCNLight()
        sun.light?.type = .directional
        sun.light?.intensity = 1000
        sun.simdEulerAngles = SIMD3<Float>(-0.9, 0.6, 0)
        scene.rootNode.addChildNode(sun)
        let amb = SCNNode()
        amb.light = SCNLight()
        amb.light?.type = .ambient
        amb.light?.intensity = 450
        scene.rootNode.addChildNode(amb)
        scene.lightingEnvironment.contents = NSColor(white: 0.7, alpha: 1)
        scene.lightingEnvironment.intensity = 1.2

        defaultMaterial.lightingModel = .physicallyBased
        defaultMaterial.diffuse.contents = NSColor(white: 0.7, alpha: 1)
        defaultMaterial.metalness.contents = NSColor(white: 0, alpha: 1)
        defaultMaterial.roughness.contents = NSColor(white: 0.7, alpha: 1)
    }

    // MARK: - 全体の作り直し
    func rebuild(doc: GLTFDocument, hidden: Set<Int>) {
        highlight.removeFromParentNode()
        ffdRoot.removeFromParentNode()
        modelRoot.childNodes.forEach { $0.removeFromParentNode() }
        nodeMap.removeAll()
        // 材質は作り直して全部の値を反映 (画像はキャッシュを使う)
        for i in 0..<doc.materials.count { applyMaterial(i, doc: doc) }

        var visited = 0
        func make(_ i: Int) -> SCNNode? {
            visited += 1
            guard visited < 200_000, nodeMap[i] == nil, doc.nodes.indices.contains(i) else { return nil }
            let n = SCNNode()
            n.name = "gltf:\(i)"
            n.simdTransform = toFloat4x4(doc.trs(i).matrix)
            n.isHidden = hidden.contains(i)
            nodeMap[i] = n
            if let mi = GLTFDocument.int(doc.node(i)["mesh"]) {
                for pi in 0..<doc.primitiveCount(mesh: mi) {
                    guard let g = geometry(doc: doc, mesh: mi, prim: pi) else { continue }
                    let gn = SCNNode(geometry: g)
                    gn.name = "prim:\(pi)"
                    gn.categoryBitMask = GLTFSceneBuilder.modelMask
                    n.addChildNode(gn)
                }
            }
            for c in doc.children(i) { if let cn = make(c) { n.addChildNode(cn) } }
            return n
        }
        for r in doc.rootNodes { if let n = make(r) { modelRoot.addChildNode(n) } }
        // 光源・カメラの目印 (大きさはモデルに合わせる) と、プレビュー用の照明
        let (lo, hi) = modelBounds
        let gizmo = max(simd_length(hi - lo) * 0.04, 0.05)
        var fileLights = 0
        for (i, n) in nodeMap {
            if let li = doc.lightIndex(node: i), doc.lights.indices.contains(li) {
                addLightGizmo(to: n, light: doc.lights[li], size: gizmo)
                fileLights += 1
            }
            if let ci = doc.cameraIndex(node: i), doc.cameras.indices.contains(ci) {
                addCameraGizmo(to: n, camera: doc.cameras[ci], size: gizmo * 2)
            }
        }
        sun.isHidden = fileLights > 0
        rebuildGrid(groundAtZero: doc.isUntitled)
    }

    // MARK: - 光源・カメラの目印
    private func constantMaterial(_ c: NSColor) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = c
        return m
    }

    private func lineNode(_ pairs: [(SIMD3<Float>, SIMD3<Float>)], color: NSColor) -> SCNNode {
        var verts: [SCNVector3] = []
        for (a, b) in pairs { verts += [SCNVector3(a.x, a.y, a.z), SCNVector3(b.x, b.y, b.z)] }
        let idx = (0..<UInt32(verts.count)).map { $0 }
        let el = SCNGeometryElement(data: idx.withUnsafeBytes { Data($0) }, primitiveType: .line,
                                    primitiveCount: verts.count / 2, bytesPerIndex: 4)
        let g = SCNGeometry(sources: [SCNGeometrySource(vertices: verts)], elements: [el])
        g.materials = [constantMaterial(color)]
        return SCNNode(geometry: g)
    }

    /// 光源: 黄色い球 + 光の向き (-Z) の線。SceneKit の光も付けて、エディタ上でも照らす
    private func addLightGizmo(to n: SCNNode, light l: [String: Any], size: Float) {
        let type = l["type"] as? String ?? "point"
        let c = GLTFDocument.dbls(l["color"]) ?? [1, 1, 1]
        let color = NSColor(srgbRed: CGFloat(GLTFEditorColor.toSRGB(c.count > 0 ? c[0] : 1)),
                            green: CGFloat(GLTFEditorColor.toSRGB(c.count > 1 ? c[1] : 1)),
                            blue: CGFloat(GLTFEditorColor.toSRGB(c.count > 2 ? c[2] : 1)), alpha: 1)
        let ball = SCNNode(geometry: SCNSphere(radius: CGFloat(size)))
        ball.geometry?.materials = [constantMaterial(.systemYellow)]
        ball.categoryBitMask = GLTFSceneBuilder.modelMask              // クリックで選べるように
        ball.name = "gizmo"
        n.addChildNode(ball)
        if type != "point" {
            n.addChildNode(lineNode([(SIMD3<Float>(0, 0, 0), SIMD3<Float>(0, 0, -size * 8))], color: .systemYellow))
        }
        let light = SCNLight()
        light.color = color
        let intensity = GLTFDocument.dbl(l["intensity"]) ?? 1
        switch type {
        case "directional":
            light.type = .directional
            light.intensity = CGFloat(min(intensity, 20) * 1000)
        case "spot":
            light.type = .spot
            let outer = GLTFDocument.dbl(GLTFDocument.dict(l["spot"])?["outerConeAngle"]) ?? (.pi / 4)
            light.spotOuterAngle = CGFloat(outer * 2 * 180 / .pi)
            light.spotInnerAngle = CGFloat(outer * 180 / .pi)
            light.intensity = CGFloat(min(intensity, 1000) * 100)
        default:
            light.type = .omni
            light.intensity = CGFloat(min(intensity, 1000) * 100)
        }
        let ln = SCNNode()
        ln.light = light
        n.addChildNode(ln)
    }

    /// カメラ: 視野の四角すいの線 + 本体の小さな箱
    private func addCameraGizmo(to n: SCNNode, camera c: [String: Any], size: Float) {
        let persp = GLTFDocument.dict(c["perspective"])
        let yfov = Float(GLTFDocument.dbl(persp?["yfov"]) ?? 0.8)
        let aspect = Float(GLTFDocument.dbl(persp?["aspectRatio"]) ?? 1.5)
        let d = size * 2, h = tan(yfov / 2) * d, w = h * aspect
        let o = SIMD3<Float>(0, 0, 0)
        let c1 = SIMD3<Float>(-w, -h, -d), c2 = SIMD3<Float>(w, -h, -d), c3 = SIMD3<Float>(w, h, -d), c4 = SIMD3<Float>(-w, h, -d)
        let up = SIMD3<Float>(0, h * 1.5, -d)
        n.addChildNode(lineNode([(o, c1), (o, c2), (o, c3), (o, c4), (c1, c2), (c2, c3), (c3, c4), (c4, c1),
                                 (c4, up), (c3, up)], color: .systemCyan))
        let body = SCNNode(geometry: SCNBox(width: CGFloat(size * 0.8), height: CGFloat(size * 0.6),
                                            length: CGFloat(size * 0.8), chamferRadius: 0))
        body.geometry?.materials = [constantMaterial(.systemCyan)]
        body.categoryBitMask = GLTFSceneBuilder.modelMask
        body.position = SCNVector3(0, 0, size * 0.4)
        body.name = "gizmo"
        n.addChildNode(body)
    }


    /// 4x4 行列を Double → Float に
    private func toFloat4x4(_ m: simd_double4x4) -> simd_float4x4 {
        simd_float4x4(SIMD4<Float>(Float(m.columns.0.x), Float(m.columns.0.y), Float(m.columns.0.z), Float(m.columns.0.w)),
                      SIMD4<Float>(Float(m.columns.1.x), Float(m.columns.1.y), Float(m.columns.1.z), Float(m.columns.1.w)),
                      SIMD4<Float>(Float(m.columns.2.x), Float(m.columns.2.y), Float(m.columns.2.z), Float(m.columns.2.w)),
                      SIMD4<Float>(Float(m.columns.3.x), Float(m.columns.3.y), Float(m.columns.3.z), Float(m.columns.3.w)))
    }

    /// ノード 1 つの変換だけを画面に反映 (ドラッグ中など、作り直さずに速く)
    func updateTransform(_ i: Int, doc: GLTFDocument) {
        nodeMap[i]?.simdTransform = toFloat4x4(doc.trs(i).matrix)
    }

    func setHidden(_ i: Int, _ hidden: Bool) { nodeMap[i]?.isHidden = hidden }

    // MARK: - 形 (SCNGeometry)
    private func geometry(doc: GLTFDocument, mesh mi: Int, prim pi: Int) -> SCNGeometry? {
        // キャッシュの鍵に「頂点データの accessor 番号」も含める。
        // 自由変形の適用や元に戻すで頂点データが差し替わったら、別の形として作り直される
        let primJ = GLTFDocument.dicts(doc.meshes[mi]["primitives"])
        let attrs = primJ.indices.contains(pi) ? (GLTFDocument.dict(primJ[pi]["attributes"]) ?? [:]) : [:]
        let key = "\(mi)_\(pi)_\(GLTFDocument.int(attrs["POSITION"]) ?? -1)_\(GLTFDocument.int(attrs["NORMAL"]) ?? -1)"
        if let g = geometryCache[key] {
            // 材質の番号だけは変わっていることがあるので付け直す
            g.materials = [material(for: GLTFDocument.int(GLTFDocument.dicts(doc.meshes[mi]["primitives"])[pi]["material"]) ?? -1)]
            return g
        }
        guard let p = doc.primitive(mesh: mi, prim: pi), !p.indices.isEmpty else { return nil }
        var sources: [SCNGeometrySource] = []
        // SIMD3<Float> は 16 バイト刻み (4 バイトの詰め物あり) なので dataStride = 16
        let posData = p.positions.withUnsafeBytes { Data($0) }
        sources.append(SCNGeometrySource(data: posData, semantic: .vertex, vectorCount: p.positions.count,
                                         usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                         dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride))
        if !p.normals.isEmpty {
            let nd = p.normals.withUnsafeBytes { Data($0) }
            sources.append(SCNGeometrySource(data: nd, semantic: .normal, vectorCount: p.normals.count,
                                             usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                             dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride))
        }
        if !p.uvs.isEmpty {
            let td = p.uvs.withUnsafeBytes { Data($0) }
            sources.append(SCNGeometrySource(data: td, semantic: .texcoord, vectorCount: p.uvs.count,
                                             usesFloatComponents: true, componentsPerVector: 2, bytesPerComponent: 4,
                                             dataOffset: 0, dataStride: MemoryLayout<SIMD2<Float>>.stride))
        }
        let idxData = p.indices.withUnsafeBytes { Data($0) }
        let element = SCNGeometryElement(data: idxData, primitiveType: .triangles,
                                         primitiveCount: p.indices.count / 3, bytesPerIndex: 4)
        let g = SCNGeometry(sources: sources, elements: [element])
        g.materials = [material(for: p.material)]
        geometryCache[key] = g
        return g
    }

    // MARK: - 材質 (SCNMaterial の物理ベース)
    func material(for i: Int) -> SCNMaterial {
        if i < 0 { return defaultMaterial }
        if let m = materialMap[i] { return m }
        let m = SCNMaterial()
        materialMap[i] = m
        return m
    }

    /// glTF の材質 i の値を SCNMaterial に反映する (編集のたびに呼ぶ)
    func applyMaterial(_ i: Int, doc: GLTFDocument) {
        let mats = doc.materials
        guard mats.indices.contains(i) else { return }
        let j = mats[i]
        let m = material(for: i)
        m.lightingModel = .physicallyBased
        let pbr = GLTFDocument.dict(j["pbrMetallicRoughness"]) ?? [:]
        let bc = GLTFDocument.dbls(pbr["baseColorFactor"]) ?? [1, 1, 1, 1]
        let factor = NSColor(srgbRed: CGFloat(GLTFEditorColor.toSRGB(bc[0])), green: CGFloat(GLTFEditorColor.toSRGB(bc[1])),
                             blue: CGFloat(GLTFEditorColor.toSRGB(bc[2])), alpha: CGFloat(bc.count > 3 ? bc[3] : 1))
        if let img = image(textureInfo: pbr["baseColorTexture"], doc: doc) {
            m.diffuse.contents = img
            m.multiply.contents = factor                      // 色の係数はテクスチャに掛ける
        } else {
            m.diffuse.contents = factor
            m.multiply.contents = NSColor.white
        }
        let metal = GLTFDocument.dbl(pbr["metallicFactor"]) ?? 1
        let rough = GLTFDocument.dbl(pbr["roughnessFactor"]) ?? 1
        if let img = image(textureInfo: pbr["metallicRoughnessTexture"], doc: doc) {
            // glTF は 1 枚の画像の G = 粗さ, B = 金属度
            m.metalness.contents = img; m.metalness.textureComponents = .blue; m.metalness.intensity = CGFloat(metal)
            m.roughness.contents = img; m.roughness.textureComponents = .green; m.roughness.intensity = CGFloat(rough)
        } else {
            m.metalness.contents = NSColor(white: CGFloat(metal), alpha: 1); m.metalness.intensity = 1
            m.roughness.contents = NSColor(white: CGFloat(rough), alpha: 1); m.roughness.intensity = 1
        }
        if let img = image(textureInfo: j["normalTexture"], doc: doc) {
            m.normal.contents = img
            m.normal.intensity = CGFloat(GLTFDocument.dbl(GLTFDocument.dict(j["normalTexture"])?["scale"]) ?? 1)
        } else {
            m.normal.contents = nil
        }
        if let img = image(textureInfo: j["occlusionTexture"], doc: doc) {
            m.ambientOcclusion.contents = img; m.ambientOcclusion.textureComponents = .red
        } else {
            m.ambientOcclusion.contents = nil
        }
        var em = GLTFDocument.dbls(j["emissiveFactor"]) ?? [0, 0, 0]
        if em.count < 3 { em = [0, 0, 0] }
        let ext = GLTFDocument.dict(j["extensions"]) ?? [:]
        let strength = GLTFDocument.dbl(GLTFDocument.dict(ext["KHR_materials_emissive_strength"])?["emissiveStrength"]) ?? 1
        if let img = image(textureInfo: j["emissiveTexture"], doc: doc) {
            m.emission.contents = img
            m.emission.intensity = CGFloat(max(em[0], max(em[1], em[2])) * strength)
        } else {
            m.emission.contents = NSColor(srgbRed: CGFloat(GLTFEditorColor.toSRGB(min(1, em[0] * strength))),
                                          green: CGFloat(GLTFEditorColor.toSRGB(min(1, em[1] * strength))),
                                          blue: CGFloat(GLTFEditorColor.toSRGB(min(1, em[2] * strength))), alpha: 1)
            m.emission.intensity = 1
        }
        // 透明: BLEND / MASK はテクスチャの透明度を使う。透過 (ガラス) は全体を半透明に
        let mode = j["alphaMode"] as? String ?? "OPAQUE"
        let trans = GLTFDocument.dbl(GLTFDocument.dict(ext["KHR_materials_transmission"])?["transmissionFactor"]) ?? 0
        m.blendMode = .alpha
        m.transparencyMode = (mode == "OPAQUE" && trans == 0) ? .default : .dualLayer
        m.transparency = CGFloat(1 - trans * 0.7)
        m.isDoubleSided = (j["doubleSided"] as? Bool) ?? false
        if let cc = GLTFDocument.dict(ext["KHR_materials_clearcoat"]) {
            m.clearCoat.contents = NSColor(white: CGFloat(GLTFDocument.dbl(cc["clearcoatFactor"]) ?? 0), alpha: 1)
            m.clearCoatRoughness.contents = NSColor(white: CGFloat(GLTFDocument.dbl(cc["clearcoatRoughnessFactor"]) ?? 0), alpha: 1)
        } else {
            m.clearCoat.contents = NSColor.black
        }
    }

    /// textureInfo → 表示用の画像 (最大 1024px に縮小してキャッシュ)
    private func image(textureInfo: Any?, doc: GLTFDocument) -> CGImage? {
        guard let info = GLTFDocument.dict(textureInfo), let ti = GLTFDocument.int(info["index"]),
              let ii = doc.imageIndex(texture: ti) else { return nil }
        return image(index: ii, doc: doc)
    }

    func image(index ii: Int, doc: GLTFDocument) -> CGImage? {
        if let c = imageCache[ii] { return c }
        guard let data = doc.imageData(ii),
              let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 1024,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        imageCache[ii] = img
        return img
    }

    // MARK: - 床の格子と選択枠
    /// モデル全体の範囲 (ワールド座標)
    var modelBounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        let (lo, hi) = modelRoot.boundingBox
        let a = SIMD3<Float>(Float(lo.x), Float(lo.y), Float(lo.z)), b = SIMD3<Float>(Float(hi.x), Float(hi.y), Float(hi.z))
        if a.x > b.x { return (SIMD3(-1, -1, -1), SIMD3(1, 1, 1)) }       // 空のとき
        return (a, b)
    }

    private func rebuildGrid(groundAtZero: Bool) {
        gridNode.removeFromParentNode()
        var (lo, hi) = modelBounds
        if groundAtZero { lo.y = 0 }
        // 新規作成直後など小さいときも、最低 1 単位 (1 m) の大きさとして扱う
        let size = max(max(hi.x - lo.x, max(hi.y - lo.y, hi.z - lo.z)), groundAtZero ? 1 : 1e-6)
        // 1 マスの大きさを 10 の累乗にそろえ (mm 単位でも m 単位でも見やすく)、モデルの 4 倍以上まで広げる
        let step = Float(pow(10, floor(log10(Double(size)))))
        let half = max(10, Int(ceil(size * 4 / step)))
        var verts: [SCNVector3] = []
        var colors: [SIMD4<Float>] = []
        for k in -half...half {
            let v = Float(k) * step
            let c: SIMD4<Float> = k == 0 ? SIMD4(0.9, 0.3, 0.3, 1) : SIMD4(0.45, 0.45, 0.5, 1)
            verts += [SCNVector3(v, lo.y, -Float(half) * step), SCNVector3(v, lo.y, Float(half) * step)]
            colors += [k == 0 ? SIMD4(0.3, 0.4, 0.9, 1) : c, k == 0 ? SIMD4(0.3, 0.4, 0.9, 1) : c]
            verts += [SCNVector3(-Float(half) * step, lo.y, v), SCNVector3(Float(half) * step, lo.y, v)]
            colors += [c, c]
        }
        let src = SCNGeometrySource(vertices: verts)
        let colorData = colors.withUnsafeBytes { Data($0) }
        let colorSrc = SCNGeometrySource(data: colorData, semantic: .color, vectorCount: colors.count,
                                         usesFloatComponents: true, componentsPerVector: 4, bytesPerComponent: 4,
                                         dataOffset: 0, dataStride: MemoryLayout<SIMD4<Float>>.stride)
        let idx = (0..<UInt32(verts.count)).map { $0 }
        let el = SCNGeometryElement(data: idx.withUnsafeBytes { Data($0) }, primitiveType: .line,
                                    primitiveCount: verts.count / 2, bytesPerIndex: 4)
        let g = SCNGeometry(sources: [src, colorSrc], elements: [el])
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = NSColor.white
        g.materials = [m]
        gridNode = SCNNode(geometry: g)
        gridNode.name = "grid"
        scene.rootNode.addChildNode(gridNode)
    }

    /// 選択中ノードの周りにオレンジの枠を出す (ノードの子にするので一緒に動く)
    func showHighlight(_ i: Int?) {
        highlight.removeFromParentNode()
        highlight.childNodes.forEach { $0.removeFromParentNode() }
        guard let i = i, let target = nodeMap[i] else { return }
        let (lo, hi) = target.boundingBox
        guard lo.x <= hi.x else { return }
        let a = SIMD3<Float>(Float(lo.x), Float(lo.y), Float(lo.z)), b = SIMD3<Float>(Float(hi.x), Float(hi.y), Float(hi.z))
        var verts: [SCNVector3] = []
        func corner(_ k: Int) -> SCNVector3 {
            SCNVector3((k & 1) == 0 ? a.x : b.x, (k & 2) == 0 ? a.y : b.y, (k & 4) == 0 ? a.z : b.z)
        }
        for k in 0..<8 { for bit in [1, 2, 4] where (k & bit) == 0 { verts += [corner(k), corner(k | bit)] } }
        let idx = (0..<UInt32(verts.count)).map { $0 }
        let el = SCNGeometryElement(data: idx.withUnsafeBytes { Data($0) }, primitiveType: .line,
                                    primitiveCount: verts.count / 2, bytesPerIndex: 4)
        let g = SCNGeometry(sources: [SCNGeometrySource(vertices: verts)], elements: [el])
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = NSColor.orange
        m.readsFromDepthBuffer = false                         // 物に隠れても見えるように
        g.materials = [m]
        let box = SCNNode(geometry: g)
        box.renderingOrder = 1000
        highlight.addChildNode(box)
        target.addChildNode(highlight)
    }

    // MARK: - 自由変形 (FFD) の表示
    static let ffdMask = 1 << 2
    private let ffdRoot = SCNNode()

    /// 変形後の頂点で、プリミティブの形を一時的に差し替えて表示する (適用前のプレビュー)
    func previewGeometry(node i: Int, prim pi: Int, positions: [SIMD3<Float>], normals: [SIMD3<Float>],
                         uvs: [SIMD2<Float>], indices: [UInt32]) {
        guard let n = nodeMap[i], let pn = n.childNode(withName: "prim:\(pi)", recursively: false),
              let old = pn.geometry else { return }
        var sources: [SCNGeometrySource] = []
        sources.append(SCNGeometrySource(data: positions.withUnsafeBytes { Data($0) }, semantic: .vertex,
                                         vectorCount: positions.count, usesFloatComponents: true, componentsPerVector: 3,
                                         bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride))
        sources.append(SCNGeometrySource(data: normals.withUnsafeBytes { Data($0) }, semantic: .normal,
                                         vectorCount: normals.count, usesFloatComponents: true, componentsPerVector: 3,
                                         bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride))
        if uvs.count == positions.count {
            sources.append(SCNGeometrySource(data: uvs.withUnsafeBytes { Data($0) }, semantic: .texcoord,
                                             vectorCount: uvs.count, usesFloatComponents: true, componentsPerVector: 2,
                                             bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD2<Float>>.stride))
        }
        let el = SCNGeometryElement(data: indices.withUnsafeBytes { Data($0) }, primitiveType: .triangles,
                                    primitiveCount: indices.count / 3, bytesPerIndex: 4)
        let g = SCNGeometry(sources: sources, elements: [el])
        g.materials = old.materials
        pn.geometry = g
    }

    /// 制御点 (黄色い球) と格子の線を表示する。lattice = nil で消す。
    /// ノードの子として置くので、ノードの位置・回転と一緒に動く (制御点はノードのローカル座標)
    func showFFD(node i: Int?, lattice: FFDLattice?, selected: Int?) {
        ffdRoot.removeFromParentNode()
        ffdRoot.childNodes.forEach { $0.removeFromParentNode() }
        guard let i = i, let lat = lattice, let target = nodeMap[i] else { return }
        let size = max(simd_length(lat.hi - lat.lo), 1e-4)
        let pointGeom = SCNSphere(radius: CGFloat(size * 0.018))
        let pm = SCNMaterial()
        pm.lightingModel = .constant
        pm.diffuse.contents = NSColor.systemYellow
        pm.readsFromDepthBuffer = false
        pointGeom.materials = [pm]
        let selGeom = SCNSphere(radius: CGFloat(size * 0.026))
        let sm = SCNMaterial()
        sm.lightingModel = .constant
        sm.diffuse.contents = NSColor.systemRed
        sm.readsFromDepthBuffer = false
        selGeom.materials = [sm]
        for (k, p) in lat.points.enumerated() {
            let n = SCNNode(geometry: k == selected ? selGeom : pointGeom)
            n.simdPosition = p
            n.name = "ffd:\(k)"
            n.categoryBitMask = GLTFSceneBuilder.ffdMask
            n.renderingOrder = 2000
            ffdRoot.addChildNode(n)
        }
        // 格子の線 (隣り合う制御点を結ぶ)
        var verts: [SCNVector3] = []
        let r = lat.res
        for k in 0...r.z { for j in 0...r.y { for i in 0...r.x {
            let p = lat.points[lat.index(i, j, k)]
            let v = SCNVector3(p.x, p.y, p.z)
            if i < r.x { let q = lat.points[lat.index(i + 1, j, k)]; verts += [v, SCNVector3(q.x, q.y, q.z)] }
            if j < r.y { let q = lat.points[lat.index(i, j + 1, k)]; verts += [v, SCNVector3(q.x, q.y, q.z)] }
            if k < r.z { let q = lat.points[lat.index(i, j, k + 1)]; verts += [v, SCNVector3(q.x, q.y, q.z)] }
        }}}
        let idx = (0..<UInt32(verts.count)).map { $0 }
        let el = SCNGeometryElement(data: idx.withUnsafeBytes { Data($0) }, primitiveType: .line,
                                    primitiveCount: verts.count / 2, bytesPerIndex: 4)
        let g = SCNGeometry(sources: [SCNGeometrySource(vertices: verts)], elements: [el])
        let lm = SCNMaterial()
        lm.lightingModel = .constant
        lm.diffuse.contents = NSColor.systemYellow.withAlphaComponent(0.7)
        lm.readsFromDepthBuffer = false
        g.materials = [lm]
        let lines = SCNNode(geometry: g)
        lines.renderingOrder = 1999
        ffdRoot.addChildNode(lines)
        target.addChildNode(ffdRoot)
    }

    /// 当たった SCNNode から制御点の番号を探す
    static func ffdIndex(of node: SCNNode) -> Int? {
        guard let n = node.name, n.hasPrefix("ffd:") else { return nil }
        return Int(n.dropFirst(4))
    }

    /// 当たった SCNNode から glTF ノード番号を探す
    static func gltfIndex(of node: SCNNode) -> Int? {
        var cur: SCNNode? = node
        while let c = cur {
            if let n = c.name, n.hasPrefix("gltf:") { return Int(n.dropFirst(5)) }
            cur = c.parent
        }
        return nil
    }
}

/// 色の変換 (glTF の係数はリニア、画面の色指定は sRGB)
enum GLTFEditorColor {
    static func toSRGB(_ x: Double) -> Double {
        let c = min(max(x, 0), 1)
        return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
    }
    static func toLinear(_ x: Double) -> Double {
        let c = min(max(x, 0), 1)
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
}
