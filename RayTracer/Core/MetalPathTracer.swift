import Foundation
import Metal
import AppKit
import simd

// =====================================================================
// MetalPathTracer.swift  — GPU (Metal) でパストレーシングする (CPU 側の準備と実行)
// ---------------------------------------------------------------------
// 処理の流れ (1 フレーム):
//   1) SceneBaker でシーン全体をワールド座標の三角形にする
//   2) 三角形の BVH を作る (CPU 版 TriangleMesh と同じ SAH 構築を使う)
//   3) 三角形・材質・光源・テクスチャを GPU が読める形 (float4 の並び) に詰めてバッファへ
//   4) 「1 画素 1 スレッド」のカーネルを何回か実行し、サンプルを足し込んでいく
//      (1 回で全サンプルを撮ると GPU が長時間ふさがり画面が固まるので、小分けにする)
//   5) 平均 → (ノイズ除去) → トーンマップ → 画像
//
// Apple シリコンは CPU と GPU が同じメモリを使う (ユニファイドメモリ) ので、
// .storageModeShared のバッファは CPU から直接読み書きでき、コピーが要りません。
// =====================================================================

// MARK: - GPU に渡すデータの形 (MetalShaders.swift の構造体と同じ並び。すべて float4)
struct GPUNode { var a: SIMD4<Float>; var b: SIMD4<Float> }
struct GPUTri { var v0: SIMD4<Float>; var e1: SIMD4<Float>; var e2: SIMD4<Float> }
struct GPUShade { var n0: SIMD4<Float>; var n1: SIMD4<Float>; var n2: SIMD4<Float>
                  var uv01: SIMD4<Float>; var uv2: SIMD4<Float>; var tng: SIMD4<Float> }
struct GPUMaterial {
    var albedo = SIMD4<Float>(0.7, 0.7, 0.7, 1)
    var emission = SIMD4<Float>(0, 0, 0, 0)
    var p0 = SIMD4<Float>(0, 1, 0, 1.5)      // 種類, 粗さ, 金属度, 屈折率
    var p1 = SIMD4<Float>(0, 0, 0, 0)        // 反射率, 透過, クリアコート, その粗さ
    var p2 = SIMD4<Float>(0, 32, 0, 0.5)     // 鏡面の強さ, 光沢, fuzz, 切り抜きしきい値
    var tex = SIMD4<Float>(-1, -1, -1, -1)   // 画像番号 (ベース, 金属粗さ, 法線, 発光)
    var mode = SIMD4<Float>(0, 0, 0, 0)      // 色の種類, 間隔, 線の太さ, 透明モード
    var colorB = SIMD4<Float>(0, 0, 0, 0)
    var uvx = SIMD4<Float>(1, 1, 0, 0)       // UV 拡大, ずらし
    var uvr = SIMD4<Float>(0, 0, 1, 0)       // 回転, 上下反転, 法線の強さ, sRGB 変換
}
struct GPULight { var pos: SIMD4<Float>; var dir: SIMD4<Float>; var color: SIMD4<Float>; var spot: SIMD4<Float> }
struct GPUUniforms {
    var camOrigin = SIMD4<Float>(0, 0, 0, 0)
    var camLowerLeft = SIMD4<Float>(0, 0, 0, 0)
    var camHorizontal = SIMD4<Float>(0, 0, 0, 0)
    var camVertical = SIMD4<Float>(0, 0, 0, 0)
    var camU = SIMD4<Float>(0, 0, 0, 0)
    var camV = SIMD4<Float>(0, 0, 0, 0)
    var sky0 = SIMD4<Float>(0, 1, 1, 0)
    var skyTop = SIMD4<Float>(0, 0, 0, 0)
    var skyBottom = SIMD4<Float>(0, 0, 0, 0)
    var misc0 = SIMD4<Float>(0, 0, 0, 0)
    var misc1 = SIMD4<Float>(0, 0, 0, 0)
}

final class MetalPathTracer {

    enum GPUError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let tracePipeline: MTLComputePipelineState
    private let auxPipeline: MTLComputePipelineState

    // 形が動かないシーンでは、三角形と BVH をフレーム間で使い回す
    private var geometryKey: Double?
    private var nodeBuf: MTLBuffer?, triBuf: MTLBuffer?, shadeBuf: MTLBuffer?
    private var triangleCount = 0
    // 材質とテクスチャも使い回す (材質の並びが同じなら)
    private var materialKey: [ObjectIdentifier] = []
    private var matBuf: MTLBuffer?
    private var texArray: MTLTexture?

    init() throws {
        guard let dev = MTLCreateSystemDefaultDevice() else { throw GPUError.message(loc("Metal に対応した GPU が見つかりません")) }
        device = dev
        guard let q = dev.makeCommandQueue() else { throw GPUError.message(loc("GPU の命令キューを作れません")) }
        queue = q
        let lib: MTLLibrary
        do {
            lib = try dev.makeLibrary(source: MetalShaders.source, options: nil)
        } catch {
            throw GPUError.message(loc("シェーダのコンパイルに失敗: \(error.localizedDescription)"))
        }
        guard let f1 = lib.makeFunction(name: "pathTrace"), let f2 = lib.makeFunction(name: "auxPass") else {
            throw GPUError.message(loc("シェーダの関数が見つかりません"))
        }
        tracePipeline = try dev.makeComputePipelineState(function: f1)
        auxPipeline = try dev.makeComputePipelineState(function: f2)
        print(loc("🟢 GPU: \(dev.name) を使用"))
    }

    var deviceName: String { device.name }

    // MARK: - 1 フレームを描く
    func render(loader: SceneLoader, baker: SceneBaker, time: Double, width W: Int, height H: Int, spp: Int,
                options: RenderOptions, isCancelled: @escaping () -> Bool,
                progress: @escaping (Double, NSImage?) -> Void, log: @escaping (String) -> Void) async throws -> NSImage? {
        let t0 = Date()
        let settings = loader.settings

        // ---- 1〜3) 形・材質・光源をバッファへ ----
        let animated = loader.sceneFile.objects.contains { $0.animation != nil } || loader.hasTimeVaryingShapes
        let world: BakedWorld?
        if !animated, geometryKey != nil, nodeBuf != nil {
            world = nil                                                     // 前のフレームの形をそのまま使う
        } else {
            let w = baker.bake(at: time)
            try uploadGeometry(w)
            geometryKey = animated ? nil : 0
            world = w
            log(String(format: loc("   GPU: 三角形 %ld 個 (準備 %.1f 秒)"), w.triangleCount, Date().timeIntervalSince(t0)))
            try uploadMaterials(w.materials)
        }
        _ = world
        guard let nodeBuf = nodeBuf, let triBuf = triBuf, let shadeBuf = shadeBuf, let matBuf = matBuf,
              let texArray = texArray else { throw GPUError.message(loc("GPU 用のデータを作れません")) }

        var lights = packLights(loader.sceneFile.lights, time: time)
        if lights.isEmpty { lights.append(GPULight(pos: SIMD4(0, 0, 0, 4), dir: .zero, color: .zero, spot: .zero)) }
        let lightBuf = device.makeBuffer(bytes: lights, length: MemoryLayout<GPULight>.stride * lights.count,
                                         options: .storageModeShared)
        var U = makeUniforms(loader: loader, time: time, width: W, height: H)
        U.misc1.x = Float(loader.sceneFile.lights.isEmpty ? 0 : lights.count)

        // ---- 出力バッファ (合計・統計・収束の印) ----
        let n = W * H
        guard let accum = device.makeBuffer(length: n * 16, options: .storageModeShared),
              let stats = device.makeBuffer(length: n * 16, options: .storageModeShared),
              let active = device.makeBuffer(length: n * 4, options: .storageModeShared) else {
            throw GPUError.message(loc("GPU のメモリが足りません"))
        }
        memset(accum.contents(), 0, n * 16)
        memset(stats.contents(), 0, n * 16)
        let activePtr = active.contents().bindMemory(to: UInt32.self, capacity: n)
        for i in 0..<n { activePtr[i] = 1 }

        func encode(_ pipeline: MTLComputePipelineState, _ cb: MTLCommandBuffer, outputs: [MTLBuffer], uniforms: GPUUniforms) {
            guard let enc = cb.makeComputeCommandEncoder() else { return }
            var u = uniforms
            enc.setComputePipelineState(pipeline)
            enc.setBuffer(nodeBuf, offset: 0, index: 0)
            enc.setBuffer(triBuf, offset: 0, index: 1)
            enc.setBuffer(shadeBuf, offset: 0, index: 2)
            enc.setBuffer(matBuf, offset: 0, index: 3)
            enc.setBuffer(lightBuf, offset: 0, index: 4)
            enc.setBytes(&u, length: MemoryLayout<GPUUniforms>.stride, index: 5)
            for (k, b) in outputs.enumerated() { enc.setBuffer(b, offset: 0, index: 6 + k) }
            enc.setTexture(texArray, index: 0)
            let tg = MTLSize(width: 8, height: 8, depth: 1)
            if device.supportsFamily(.apple4) || device.supportsFamily(.mac2) {
                // 端数のあるグループ分けができる GPU (Apple シリコン / 最近の Intel Mac の GPU)
                enc.dispatchThreads(MTLSize(width: W, height: H, depth: 1), threadsPerThreadgroup: tg)
            } else {
                // 古い GPU: 8×8 の倍数に切り上げて起動 (はみ出した分はカーネルの先頭で return する)
                enc.dispatchThreadgroups(MTLSize(width: (W + 7) / 8, height: (H + 7) / 8, depth: 1), threadsPerThreadgroup: tg)
            }
            enc.endEncoding()
        }

        func run(_ cb: MTLCommandBuffer) async throws {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                cb.addCompletedHandler { _ in c.resume() }
                cb.commit()
            }
            if let e = cb.error { throw GPUError.message(loc("GPU の実行エラー: \(e.localizedDescription)")) }
        }

        // ---- ノイズ除去用の補助情報 ----
        var aux: DenoiseAux? = nil
        if options.denoise {
            guard let albBuf = device.makeBuffer(length: n * 16, options: .storageModeShared),
                  let nrmBuf = device.makeBuffer(length: n * 16, options: .storageModeShared),
                  let cb = queue.makeCommandBuffer() else { throw GPUError.message(loc("補助バッファを作れません")) }
            encode(auxPipeline, cb, outputs: [albBuf, nrmBuf], uniforms: U)
            try await run(cb)
            let a = albBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
            let nm = nrmBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
            var alb = [SIMD3<Float>](repeating: .zero, count: n)
            var nrm = [SIMD3<Float>](repeating: .zero, count: n)
            var dep = [Float](repeating: .infinity, count: n)
            for i in 0..<n {
                alb[i] = SIMD3(a[i].x, a[i].y, a[i].z)
                nrm[i] = SIMD3(nm[i].x, nm[i].y, nm[i].z)
                dep[i] = nm[i].w
            }
            aux = DenoiseAux(albedo: alb, normal: nrm, depth: dep)
        }

        // ---- 4) サンプルを小分けにして積み上げる ----
        let acc = accum.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let st = stats.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        func linear() -> [SIMD3<Float>] {
            (0..<n).map { i in let c = acc[i]; return SIMD3(c.x, c.y, c.z) / max(c.w, 1) }
        }
        let sampler = AdaptiveSampler(width: W, height: H)
        let adaptive = options.adaptive && spp > sampler.minSamples
        U.misc1.w = adaptive ? 1 : 0
        U.misc1.y = Float(UInt32(truncatingIfNeeded: Int(time * 1000)) % 100_000)
        var done = 0
        var batch = 1
        var lastPreview = Date()
        while done < spp {
            if isCancelled() { break }
            let k = min(batch, spp - done)
            U.misc0.z = Float(done)
            U.misc1.z = Float(k)
            guard let cb = queue.makeCommandBuffer() else { break }
            let start = Date()
            encode(tracePipeline, cb, outputs: [accum, stats, active], uniforms: U)
            try await run(cb)
            done += k
            // 1 回の実行が 0.15 秒くらいになるよう、次のサンプル数を調整 (画面が固まらない程度)
            let per = Date().timeIntervalSince(start) / Double(k)
            batch = max(1, min(32, Int(0.15 / max(per, 1e-4))))

            var finished = false
            if adaptive && done >= sampler.minSamples {
                var ls = [Float](repeating: 0, count: n), lq = ls
                var cnt = [Int32](repeating: 0, count: n)
                for i in 0..<n { ls[i] = st[i].x; lq[i] = st[i].y; cnt[i] = Int32(acc[i].w) }
                sampler.load(lumSum: ls, lumSq: lq, count: cnt)
                finished = sampler.updateActive() == 0
                for i in 0..<n { activePtr[i] = sampler.active[i] ? 1 : 0 }
            }
            let p = finished ? 1.0 : Double(done) / Double(spp)
            var img: NSImage? = nil
            if Date().timeIntervalSince(lastPreview) > 0.5 || done >= spp || finished {
                img = PathTracingEngine.makeImage(linear: linear(), width: W, height: H, settings: settings)
                lastPreview = Date()
            }
            await MainActor.run { progress(p, img) }
            if finished { break }
        }

        // ---- 5) 仕上げ ----
        var lin = linear()
        if let a = aux {
            var vars = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let c = max(acc[i].w, 1), m = st[i].x / c
                vars[i] = max(0, st[i].y / c - m * m) / c
            }
            lin = Denoiser.denoise(color: lin, aux: a, variance: vars, width: W, height: H)
        }
        log(String(format: loc("   GPU: %d サンプル / %.1f 秒"), done, Date().timeIntervalSince(t0)))
        return PathTracingEngine.makeImage(linear: lin, width: W, height: H, settings: settings)
    }

    // MARK: - 形をバッファへ
    private func uploadGeometry(_ w: BakedWorld) throws {
        var positions = w.positions, normals = w.normals, uvs = w.uvs, indices = w.indices, mats = w.triMaterial
        if indices.count < 3 {
            // 物が何も無いシーン: 見えない所に小さな三角形を 1 つ置く (空だけ描くため)
            positions = [SIMD3(0, -1e6, 0), SIMD3(1e-3, -1e6, 0), SIMD3(0, -1e6, 1e-3)]
            normals = [SIMD3(0, 1, 0), SIMD3(0, 1, 0), SIMD3(0, 1, 0)]
            uvs = [.zero, .zero, .zero]; indices = [0, 1, 2]; mats = [0]
        }
        let (nodes, order) = TriangleMesh.buildBVH(positions: positions, indices: indices)
        func bits(_ i: Int) -> Float { Float(bitPattern: UInt32(bitPattern: Int32(truncatingIfNeeded: i))) }
        let gpuNodes = nodes.map { nd in
            GPUNode(a: SIMD4(nd.bmin.x, nd.bmin.y, nd.bmin.z, bits(Int(nd.start))),
                    b: SIMD4(nd.bmax.x, nd.bmax.y, nd.bmax.z, bits(Int(nd.count))))
        }
        var tris = [GPUTri](); tris.reserveCapacity(order.count)
        var shade = [GPUShade](); shade.reserveCapacity(order.count)
        for t in order {
            let s = Int(t)
            let i0 = Int(indices[3 * s]), i1 = Int(indices[3 * s + 1]), i2 = Int(indices[3 * s + 2])
            let a = positions[i0], b = positions[i1], c = positions[i2]
            let m = s < mats.count ? Int(mats[s]) : 0
            tris.append(GPUTri(v0: SIMD4(a.x, a.y, a.z, bits(m)), e1: SIMD4(b - a, 0), e2: SIMD4(c - a, 0)))
            let n0 = i0 < normals.count ? normals[i0] : .zero, n1 = i1 < normals.count ? normals[i1] : .zero
            let n2 = i2 < normals.count ? normals[i2] : .zero
            let t0 = i0 < uvs.count ? uvs[i0] : .zero, t1 = i1 < uvs.count ? uvs[i1] : .zero, t2 = i2 < uvs.count ? uvs[i2] : .zero
            // 法線マップ用の接線: 三角形の UV の変化から求める (glTF の決まりに合わせ、画像の上向きが +Y)
            var tng = SIMD4<Float>(0, 0, 0, 1)
            let dp1 = b - a, dp2 = c - a, d1 = t1 - t0, d2 = t2 - t0
            let r = d1.x * d2.y - d1.y * d2.x
            if abs(r) > 1e-12 {
                let T = (dp1 * d2.y - dp2 * d1.y) / r
                let bDown = (dp2 * d1.x - dp1 * d2.x) / r
                let nAvg = n0 + n1 + n2
                let sign: Float = simd_dot(simd_cross(nAvg, T), -bDown) < 0 ? -1 : 1
                if simd_length(T) > 0 { tng = SIMD4(simd_normalize(T), sign) }
            }
            shade.append(GPUShade(n0: SIMD4(n0, 0), n1: SIMD4(n1, 0), n2: SIMD4(n2, 0),
                                  uv01: SIMD4(t0.x, t0.y, t1.x, t1.y), uv2: SIMD4(t2.x, t2.y, 0, 0), tng: tng))
        }
        guard let nb = device.makeBuffer(bytes: gpuNodes, length: MemoryLayout<GPUNode>.stride * gpuNodes.count, options: .storageModeShared),
              let tb = device.makeBuffer(bytes: tris, length: MemoryLayout<GPUTri>.stride * tris.count, options: .storageModeShared),
              let sb = device.makeBuffer(bytes: shade, length: MemoryLayout<GPUShade>.stride * shade.count, options: .storageModeShared) else {
            throw GPUError.message(loc("GPU のメモリが足りません (三角形 \(tris.count) 個)"))
        }
        nodeBuf = nb; triBuf = tb; shadeBuf = sb
        triangleCount = tris.count
    }

    // MARK: - 材質とテクスチャ
    private func uploadMaterials(_ materials: [Material]) throws {
        let key = materials.map { ObjectIdentifier($0) }
        if key == materialKey, matBuf != nil, texArray != nil { return }
        // テクスチャ画像を集める (同じ画像は 1 枚にまとめる)
        var sources: [(w: Int, h: Int, rgba: (Int, Int) -> SIMD4<UInt8>)] = []
        var slotOf: [ObjectIdentifier: Int] = [:]
        func slot(_ obj: AnyObject, w: Int, h: Int, _ px: @escaping (Int, Int) -> SIMD4<UInt8>) -> Float {
            let id = ObjectIdentifier(obj)
            if let s = slotOf[id] { return Float(s) }
            sources.append((w, h, px)); slotOf[id] = sources.count - 1
            return Float(sources.count - 1)
        }
        func imageSlot(_ t: ImageTexture) -> Float {
            guard !t.pixels.isEmpty else { return -1 }
            return slot(t, w: t.width, h: t.height) { x, y in
                let c = t.pixels[y * t.width + x]
                return SIMD4(UInt8(min(255, max(0, c.x * 255))), UInt8(min(255, max(0, c.y * 255))),
                             UInt8(min(255, max(0, c.z * 255))), 255)
            }
        }
        func rgbaSlot(_ r: TextureRef?) -> Float {
            guard let r = r else { return -1 }
            let t = r.texture
            return slot(t, w: t.width, h: t.height) { x, y in
                let o = (y * t.width + x) * 4
                return SIMD4(t.px[o], t.px[o + 1], t.px[o + 2], t.px[o + 3])
            }
        }
        func solid(_ t: Texture) -> SIMD3<Float>? {
            if let s = t as? SolidTexture { return SIMD3(Float(s.color.x), Float(s.color.y), Float(s.color.z)) }
            if let g = t as? GradientTexture { let c = (g.colorA + g.colorB) / 2; return SIMD3(Float(c.x), Float(c.y), Float(c.z)) }
            return nil
        }
        /// 一般のテクスチャを材質の「色」の欄に設定する
        func applyTexture(_ t: Texture, to g: inout GPUMaterial) {
            if let c = solid(t) { g.albedo = SIMD4(c, 1); g.mode.x = 0; return }
            if let ch = t as? CheckerTexture {
                g.mode = SIMD4(1, Float(ch.scale), 0, 0)
                g.albedo = SIMD4(solid(ch.a) ?? SIMD3(1, 1, 1), 1)
                g.colorB = SIMD4(solid(ch.b) ?? SIMD3(0, 0, 0), 0)
                return
            }
            if let gr = t as? GridTexture {
                g.mode = SIMD4(2, Float(gr.spacing), Float(gr.width), 0)
                g.albedo = SIMD4(Float(gr.base.x), Float(gr.base.y), Float(gr.base.z), 1)
                g.colorB = SIMD4(Float(gr.line.x), Float(gr.line.y), Float(gr.line.z), 0)
                return
            }
            if let im = t as? ImageTexture {
                g.mode.x = 3; g.tex.x = imageSlot(im)
                g.uvx = SIMD4(Float(im.uvScale.x), Float(im.uvScale.y), Float(im.uvOffset.x), Float(im.uvOffset.y))
                g.uvr.y = 1                                           // CPU の画像テクスチャは上下が逆
                if g.tex.x < 0 { g.mode.x = 0 }
                return
            }
            let c = t.sample(u: 0.5, v: 0.5, point: .zero)
            g.albedo = SIMD4(Float(c.x), Float(c.y), Float(c.z), 1)
        }
        func v3(_ v: Vec3) -> SIMD3<Float> { SIMD3(Float(v.x), Float(v.y), Float(v.z)) }

        var gpu: [GPUMaterial] = []
        for m in materials {
            var g = GPUMaterial()
            switch m {
            case let d as DiffuseMaterial:
                g.p0.x = 0; applyTexture(d.texture, to: &g)
            case let p as PhongMaterial:
                g.p0.x = 1; applyTexture(p.diffuse, to: &g)
                g.p1.x = Float(p.reflectivity)
                g.p2.x = Float((p.specular.x + p.specular.y + p.specular.z) / 3); g.p2.y = Float(p.shininess)
            case let mt as MetalMaterial:
                g.p0.x = 2; applyTexture(mt.texture, to: &g)
                g.p1.x = Float(mt.reflectivity); g.p2.z = Float(mt.fuzz)
            case let gl as DielectricMaterial:
                g.p0.x = 3; g.albedo = SIMD4(v3(gl.color), 1); g.p0.w = Float(gl.ior)
            case let e as EmissiveMaterial:
                g.p0.x = 4; g.albedo = SIMD4(0, 0, 0, 1)
                let c = solid(e.texture) ?? v3(e.texture.sample(u: 0.5, v: 0.5, point: .zero))
                g.emission = SIMD4(c * Float(e.strength), 0)
            case let pb as PBRMaterial:
                g.p0.x = 5; applyTexture(pb.albedoTex, to: &g)
                g.p0.y = solid(pb.roughnessTex)?.x ?? 0.5
                g.p0.z = Float(pb.metallic)
                if let et = pb.emissionTex { g.emission = SIMD4((solid(et) ?? .zero) * Float(pb.emissionStrength), 0) }
            case let gm as GLTFMaterial:
                g.p0 = SIMD4(6, Float(gm.roughness), Float(gm.metallic), Float(gm.ior))
                g.albedo = SIMD4(Float(gm.baseColor.x), Float(gm.baseColor.y), Float(gm.baseColor.z), Float(gm.baseColor.w))
                g.emission = SIMD4(v3(gm.emissive), 0)
                g.p1 = SIMD4(0, Float(gm.transmission), Float(gm.clearcoat), Float(gm.clearcoatRoughness))
                g.p2.w = Float(gm.alphaCutoff)
                g.tex = SIMD4(rgbaSlot(gm.baseTex), rgbaSlot(gm.mrTex), rgbaSlot(gm.normalTex), rgbaSlot(gm.emissiveTex))
                g.mode = SIMD4(g.tex.x >= 0 ? 3 : 0, 0, 0, gm.hasCutout ? Float(gm.alphaMode) : 0)
                if let b = gm.baseTex {
                    g.uvx = SIMD4(Float(b.scale.x), Float(b.scale.y), Float(b.offset.x), Float(b.offset.y))
                    g.uvr.x = Float(b.rotation)
                }
                g.uvr.z = Float(gm.normalScale)
                g.uvr.w = 1                                               // glTF の色の画像は sRGB
            default:
                let c = m.albedo(u: 0.5, v: 0.5, point: .zero)
                g.albedo = SIMD4(Float(c.x), Float(c.y), Float(c.z), 1)
            }
            gpu.append(g)
        }
        if gpu.isEmpty { gpu.append(GPUMaterial()) }
        guard let mb = device.makeBuffer(bytes: gpu, length: MemoryLayout<GPUMaterial>.stride * gpu.count, options: .storageModeShared) else {
            throw GPUError.message(loc("材質のバッファを作れません"))
        }
        matBuf = mb
        texArray = try makeTextureArray(sources)
        materialKey = key
    }

    /// 画像を同じ大きさにそろえて、テクスチャ配列 (texture2d_array) にする
    private func makeTextureArray(_ sources: [(w: Int, h: Int, rgba: (Int, Int) -> SIMD4<UInt8>)]) throws -> MTLTexture {
        let count = max(1, sources.count)
        let maxSide = sources.map { max($0.w, $0.h) }.max() ?? 1
        // 枚数が多いときは小さめにしてメモリを抑える (1024² = 4MB / 2048² = 16MB)
        let S = sources.isEmpty ? 1 : min(sources.count > 12 ? 1024 : 2048, max(64, maxSide))
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        desc.pixelFormat = .rgba8Unorm
        desc.width = S; desc.height = S; desc.arrayLength = count
        desc.usage = .shaderRead
        // Apple シリコン (CPU と GPU がメモリを共有) は .shared。
        // Intel Mac の GPU (AMD / Intel) は共有テクスチャを作れないので .managed (CPU 側の写しを GPU へ送る)
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let tex = device.makeTexture(descriptor: desc) else { throw GPUError.message(loc("テクスチャを作れません")) }
        var slices = [[UInt8]](repeating: [], count: count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: sources.count) { k in
            let src = sources[k]
            var buf = [UInt8](repeating: 0, count: S * S * 4)
            for y in 0..<S {
                let sy = min(src.h - 1, y * src.h / S)
                for x in 0..<S {
                    let c = src.rgba(min(src.w - 1, x * src.w / S), sy)
                    let o = (y * S + x) * 4
                    buf[o] = c.x; buf[o + 1] = c.y; buf[o + 2] = c.z; buf[o + 3] = c.w
                }
            }
            lock.lock(); slices[k] = buf; lock.unlock()
        }
        for k in 0..<count {
            let data = slices[k].isEmpty ? [UInt8](repeating: 255, count: S * S * 4) : slices[k]
            data.withUnsafeBytes { raw in
                tex.replace(region: MTLRegionMake2D(0, 0, S, S), mipmapLevel: 0, slice: k,
                            withBytes: raw.baseAddress!, bytesPerRow: S * 4, bytesPerImage: S * S * 4)
            }
        }
        return tex
    }

    // MARK: - 光源
    private func packLights(_ configs: [LightConfig], time: Double) -> [GPULight] {
        var out: [GPULight] = []
        func v(_ a: [Double]?, _ d: SIMD3<Float>) -> SIMD3<Float> {
            guard let a = a, a.count >= 3 else { return d }
            return SIMD3(Float(a[0]), Float(a[1]), Float(a[2]))
        }
        for c in configs {
            let col = v(c.color, SIMD3(1, 1, 1)) * Float(c.intensity)
            let shadows: Float = (c.castShadows ?? true) ? 1 : 0
            let p = AnimEval.lightPosition(of: c, at: time).map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) } ?? .zero
            switch c.type {
            case "ambient":
                out.append(GPULight(pos: SIMD4(0, 0, 0, 4), dir: .zero, color: SIMD4(col, 0), spot: .zero))
            case "point":
                out.append(GPULight(pos: SIMD4(p, 0), dir: SIMD4(0, 0, 0, Float(c.radius ?? 0)), color: SIMD4(col, shadows), spot: .zero))
            case "directional", "sun":
                let travel = simd_normalize(v(c.direction, SIMD3(0, -1, 0)))
                out.append(GPULight(pos: SIMD4(0, 0, 0, 1), dir: SIMD4(-travel, Float(c.radius ?? 0)),
                                    color: SIMD4(col, shadows), spot: .zero))
            case "spot":
                let d = simd_normalize(v(c.direction, SIMD3(0, -1, 0)))
                let angle = c.spotAngle ?? 30, fall = c.spotFalloff ?? 10
                out.append(GPULight(pos: SIMD4(p, 2), dir: SIMD4(d, 0), color: SIMD4(col, shadows),
                                    spot: SIMD4(Float(cos(angle * .pi / 180)), Float(cos((angle + fall) * .pi / 180)), 0, 0)))
            case "area":
                out.append(GPULight(pos: SIMD4(p, 3), dir: .zero, color: SIMD4(col, shadows),
                                    spot: SIMD4(0, 0, Float(c.radius ?? 1), 0)))
            default:
                break
            }
        }
        return out
    }

    // MARK: - カメラと空 (CPU 版の Camera と同じ計算)
    private func makeUniforms(loader: SceneLoader, time: Double, width W: Int, height H: Int) -> GPUUniforms {
        var U = GPUUniforms()
        let cfg = loader.sceneFile.camera
        let pose = AnimEval.cameraPose(of: cfg, at: time)
        let pos = pose.pos, target = pose.target
        let aspect = Double(W) / Double(H)
        let h = tan(cfg.fov * .pi / 180 / 2)
        let vpH = 2 * h, vpW = aspect * vpH
        let focus = cfg.focusDistance ?? (pos - target).length
        let w = (pos - target).normalized
        let u = AnimEval.cameraUp(of: cfg, at: time).cross(w).normalized
        let vv = w.cross(u)
        let horizontal = focus * vpW * u, vertical = focus * vpH * vv
        let lowerLeft = pos - horizontal / 2 - vertical / 2 - focus * w
        func f4(_ v: Vec3, _ w: Float = 0) -> SIMD4<Float> { SIMD4(Float(v.x), Float(v.y), Float(v.z), w) }
        U.camOrigin = f4(pos); U.camLowerLeft = f4(lowerLeft)
        U.camHorizontal = f4(horizontal); U.camVertical = f4(vertical)
        U.camU = f4(u); U.camV = f4(vv, Float(cfg.aperture / 2))
        if let sky = loader.skybox {
            let type: Float
            switch sky.type {
            case "color": type = 1
            case "gradient": type = 2
            case "procedural": type = 3
            default: type = 0
            }
            U.sky0 = SIMD4(type, Float(sky.intensity ?? 1), Float(sky.lightScale ?? 1), Float(sky.fogDensity ?? 0))
            U.skyTop = f4(sky.topColorVec); U.skyBottom = f4(sky.bottomColorVec)
        }
        U.misc0 = SIMD4(Float(W), Float(H), 0, Float(max(1, loader.settings.maxDepth)))
        return U
    }
}
