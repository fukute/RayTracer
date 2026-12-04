import Foundation
import AppKit
import simd

// MARK: - Render Quality (defined before PathTracingEngine)
enum RenderQuality {
    case preview, medium, full
}

// MARK: - Path Tracing Integrator (GI)
// Replaces the basic Integrator for high-quality rendering
final class PathTracer {
    let maxDepth: Int
    let lights: [Light]
    let skybox: SkyboxConfig?
    let useNEE: Bool   // Next Event Estimation (direct light sampling)

    init(maxDepth: Int, lights: [Light], skybox: SkyboxConfig? = nil, useNEE: Bool = true) {
        self.maxDepth = maxDepth
        self.lights = lights
        self.skybox = skybox
        self.useNEE = useNEE
    }

    // MARK: - Li: Radiance along ray
    func Li(ray: Ray, world: World, depth: Int = 0) -> Vec3 {
        guard depth < maxDepth else { return .black }

        guard let hit = world.hit(ray, tMin: 1e-4, tMax: .infinity) else {
            // depth > 0 = 物体で跳ね返ってきた光 → 環境光として使うので lightScale を掛ける
            let s = (depth > 0) ? (skybox?.lightScale ?? 1.0) : 1.0
            return s * background(ray: ray)
        }

        // 距離フォグ: 命中点までの距離 t が大きいほど背景色に近づける
        func fogged(_ c: Vec3) -> Vec3 {
            guard let d = skybox?.fogDensity, d > 0 else { return c }
            let f = 1 - exp(-d * hit.t)
            return c + f * (background(ray: ray) - c)
        }

        let mat = hit.material!
        let Le = mat.emitted(u: hit.u, v: hit.v, point: hit.point)

        // Emissive material — return emission directly
        guard let scatter = mat.scatter(ray: ray, hit: hit) else {
            return fogged(Le)
        }

        var Lo = Le

        // Next Event Estimation: Direct lighting
        if useNEE {
            Lo = Lo + directLighting(hit: hit, world: world, material: mat, viewDir: -ray.direction)
        }

        // Indirect lighting via path continuation
        let indirect = Li(ray: scatter.scattered, world: world, depth: depth + 1)

        // Russian Roulette path termination (depth > 3)
        if depth >= 3 {
            let maxComponent = max(scatter.attenuation.x, max(scatter.attenuation.y, scatter.attenuation.z))
            let survivalProb = min(maxComponent, 0.95)
            if Rand.double() > survivalProb { return fogged(Lo) }
            Lo = Lo + scatter.attenuation * indirect / survivalProb
        } else {
            Lo = Lo + scatter.attenuation * indirect
        }

        return fogged(Lo)
    }

    // MARK: - Direct Lighting (NEE)
    private func directLighting(hit: HitRecord, world: World, material: Material, viewDir: Vec3) -> Vec3 {
        var result = Vec3.zero

        for light in lights {
            let sample = light.illuminate(point: hit.point, normal: hit.normal, world: world, time: 0)
            guard !sample.inShadow else { continue }

            let nDotL = max(0, hit.normal.dot(sample.direction))
            guard nDotL > 0 else { continue }

            // glTF の PBR 材質 (テクスチャ込みの metallic / roughness で Cook-Torrance)
            if let g = material as? GLTFMaterial {
                result = result + g.directLight(hit: hit, toLight: sample.direction, view: viewDir) * sample.color

            // Phong BRDF
            } else if let phong = material as? PhongMaterial {
                let diffuse  = phong.albedo(u: hit.u, v: hit.v, point: hit.point) * nDotL
                let reflected = (-sample.direction).reflect(normal: hit.normal)
                let spec     = pow(max(0, reflected.dot(viewDir)), phong.shininess)
                let specular = phong.specular * spec
                result = result + (diffuse + specular) * sample.color

            // Lambertian BRDF
            } else if let diff = material as? DiffuseMaterial {
                result = result + diff.albedo(u: hit.u, v: hit.v, point: hit.point)
                    * nDotL * sample.color

            // PBR (Cook-Torrance microfacet)
            } else if let pbr = material as? PBRMaterial {
                result = result + cookTorranceBRDF(
                    hit: hit, light: sample.direction,
                    view: viewDir, material: pbr) * sample.color * nDotL

            // Metal
            } else if let metal = material as? MetalMaterial {
                result = result + metal.albedo(u: hit.u, v: hit.v, point: hit.point)
                    * nDotL * sample.color * (0.3 * metal.fuzz)  // 完全な鏡(fuzz=0)は拡散成分なし

            } else {
                result = result + material.albedo(u: hit.u, v: hit.v, point: hit.point)
                    * nDotL * sample.color
            }
        }

        // Ambient
        for light in lights {
            if let ambient = light as? AmbientLight {
                result = result + ambient.color * ambient.intensity
                    * material.albedo(u: hit.u, v: hit.v, point: hit.point)
            }
        }

        return result
    }

    // MARK: - Cook-Torrance BRDF
    private func cookTorranceBRDF(hit: HitRecord, light: Vec3, view: Vec3, material: PBRMaterial) -> Vec3 {
        let n = hit.normal
        let h = (light + view).normalized
        let nDotV = max(0.001, n.dot(view))
        let nDotL = max(0.001, n.dot(light))
        let nDotH = max(0, n.dot(h))
        let vDotH = max(0, view.dot(h))

        let roughness = material.roughnessTex.sample(u: hit.u, v: hit.v, point: hit.point).x
        let r2 = roughness * roughness

        // GGX Normal Distribution
        let d = r2 / (.pi * pow(nDotH * nDotH * (r2 - 1) + 1, 2) + 1e-7)

        // Schlick-GGX Geometry
        let k = pow(roughness + 1, 2) / 8
        let g1v = nDotV / (nDotV * (1 - k) + k)
        let g1l = nDotL / (nDotL * (1 - k) + k)
        let g = g1v * g1l

        // Fresnel (Schlick)
        let albedo = material.albedo(u: hit.u, v: hit.v, point: hit.point)
        let f0 = material.metallic > 0.5 ? albedo : Vec3(0.04, 0.04, 0.04)
        let f = f0 + (Vec3(1,1,1) - f0) * Double(pow(1 - vDotH, 5))

        let specular = f * d * g / (4 * nDotV * nDotL + 1e-7)
        let kD = (Vec3(1,1,1) - f) * (1 - material.metallic)
        let diffuse = kD * albedo / .pi

        return diffuse + specular
    }

    // MARK: - Background / Skybox
    private func background(ray: Ray) -> Vec3 {
        guard let skybox = skybox else {
            let t = 0.5 * (ray.direction.normalized.y + 1.0)
            return (1 - t) * Vec3(1.0, 1.0, 1.0) + t * Vec3(0.5, 0.7, 1.0)
        }
        switch skybox.type {
        case "color":
            return skybox.topColorVec * (skybox.intensity ?? 1)

        case "gradient":
            let t = 0.5 * (ray.direction.normalized.y + 1.0)
            return ((1-t) * skybox.bottomColorVec + t * skybox.topColorVec) * (skybox.intensity ?? 1)

        case "procedural":
            return proceduralSky(dir: ray.direction.normalized) * (skybox.intensity ?? 1)

        default:
            let t = 0.5 * (ray.direction.normalized.y + 1.0)
            return (1 - t) * Vec3(1, 1, 1) + t * Vec3(0.5, 0.7, 1.0)
        }
    }

    private func proceduralSky(dir: Vec3) -> Vec3 {
        // Sun
        let sunDir = Vec3(0.5, 0.9, 0.2).normalized
        let sunDot = max(0, dir.dot(sunDir))
        let sun = Vec3(1.0, 0.95, 0.85) * (Double(pow(sunDot, 256)) * 20.0)
        let sunGlow = Vec3(1.0, 0.8, 0.5) * (Double(pow(sunDot, 8)) * 0.5)

        // Sky gradient
        let y = dir.y
        let sky: Vec3
        if y >= 0 {
            sky = (1-y) * Vec3(0.6, 0.8, 1.0) + y * Vec3(0.15, 0.35, 0.75)
        } else {
            sky = (1+y) * Vec3(0.6, 0.8, 1.0) + (-y) * Vec3(0.8, 0.75, 0.7)
        }

        return sky + sun + sunGlow
    }
}

// MARK: - レンダラの選択
/// どの方法で描くか (メイン画面で選ぶ)
enum RenderBackend: String, CaseIterable, Identifiable {
    case cpu = "CPU パストレーシング"
    case metal = "GPU (Metal) パストレーシング"
    case sceneKit = "GPU 高速プレビュー (SceneKit)"
    var id: String { rawValue }
    var note: String {
        switch self {
        case .cpu: return loc("すべての形をそのまま (数式で) 計算。最も正確ですが時間がかかります。")
        case .metal: return loc("すべての形を三角形にして GPU で計算。映り込み・影・ガラスもそのままで、CPU の何倍も速く描けます。")
        case .sceneKit: return loc("ゲームと同じ方法で描く下書き用。1 フレーム一瞬ですが、映り込みや影は簡略です。")
        }
    }
}

/// 描画の設定
struct RenderOptions {
    var backend: RenderBackend = .cpu
    /// ノイズ除去 (少ないサンプル数でもきれいに)
    var denoise = false
    /// 適応サンプリング (収束した画素は早めに打ち切る)
    var adaptive = false
}

// MARK: - High-Quality Render Engine (Path Traced)
final class PathTracingEngine {
    let sceneLoader: SceneLoader
    var onProgress: ((Double, NSImage?) -> Void)?
    var isCancelled = false
    var options = RenderOptions()
    /// ログへの出力 (GPU が使えないときの理由など)
    var onLog: ((String) -> Void)?

    // GPU / SceneKit 用の準備物は、アニメーションの全フレームで使い回す
    private lazy var baker = SceneBaker(loader: sceneLoader)
    private var metalTracer: MetalPathTracer?
    private var metalFailed = false
    private var sceneKitRenderer: SceneKitFrameRenderer?

    init(sceneLoader: SceneLoader) {
        self.sceneLoader = sceneLoader
    }

    func renderFrame(at time: Double = 0, quality: RenderQuality = .full) async -> NSImage? {
        // isCancelled はここで戻さない (アニメーション書き出し中に「中止」しても、
        // 次のフレームで解除されて止まらない不具合があったため)。エンジンは描画ごとに新しく作る。
        let settings = sceneLoader.settings
        let W: Int
        let H: Int
        let spp: Int

        switch quality {
        case .preview:
            W = max(1, settings.width / 4)
            H = max(1, settings.height / 4)
            spp = 4
        case .medium:
            W = max(1, settings.width / 2)
            H = max(1, settings.height / 2)
            spp = 16
        case .full:
            W = settings.width
            H = settings.height
            spp = settings.samplesPerPixel
        }

        // ---- GPU で描く場合 (失敗したら CPU で描き直す) ----
        switch options.backend {
        case .metal:
            if !metalFailed {
                if metalTracer == nil {
                    do { metalTracer = try MetalPathTracer() } catch {
                        metalFailed = true
                        onLog?(loc("⚠️ GPU (Metal) を使えないため CPU で描きます: \(error.localizedDescription)"))
                    }
                }
                if let mt = metalTracer {
                    do {
                        return try await mt.render(loader: sceneLoader, baker: baker, time: time, width: W, height: H,
                                                   spp: spp, options: options, isCancelled: { [weak self] in self?.isCancelled ?? true },
                                                   progress: { [weak self] p, img in self?.onProgress?(p, img) },
                                                   log: { [weak self] m in self?.onLog?(m) })
                    } catch {
                        metalFailed = true
                        onLog?(loc("⚠️ GPU (Metal) の描画に失敗したため CPU で描きます: \(error.localizedDescription)"))
                    }
                }
            }
        case .sceneKit:
            if sceneKitRenderer == nil { sceneKitRenderer = SceneKitFrameRenderer(loader: sceneLoader, baker: baker) }
            if let img = await sceneKitRenderer?.render(time: time, width: W, height: H) { return img }
            onLog?(loc("⚠️ SceneKit で描けなかったため CPU で描きます"))
        case .cpu:
            break
        }

        let (world, camera) = sceneLoader.buildWorld(at: time)
        let pathTracer = PathTracer(
            maxDepth: settings.maxDepth,
            lights: LightFactory.makeLights(from: sceneLoader.sceneFile.lights, time: time),
            skybox: sceneLoader.skybox,
            useNEE: true)

        let toneMap = parseToneMap(settings.toneMapping)

        // ---- 並列化の設計 ----
        // 画面を 16×16 の「タイル」に分け、タイル単位で全コアに配る (DispatchQueue.concurrentPerform)。
        //  ・各タイルは別々のピクセルだけに書き込む → ロック不要
        //  ・タイルは空いたコアから順に取っていく → 重いタイルがあっても全コアが働き続ける
        //  ・サンプルは「ラウンド」に分けて進め、ラウンドごとに途中経過を表示 (プログレッシブ)
        let tile = 16
        let tilesX = (W + tile - 1) / tile
        let tilesY = (H + tile - 1) / tile
        let tileCount = tilesX * tilesY

        let acc = UnsafeMutablePointer<Vec3>.allocate(capacity: W * H)
        acc.initialize(repeating: .zero, count: W * H)
        defer { acc.deallocate() }

        // 最初は 1 サンプルだけで素早く 1 枚目を表示し、その後 1,2,4,8... と倍々に増やす。
        // → 「開始してから最初の絵が出るまで」が短く、その後は精度が上がっていく。
        var schedule: [Int] = []
        var remaining = spp, next = 1
        while remaining > 0 {
            let n = min(next, remaining)
            schedule.append(n); remaining -= n
            if schedule.count >= 2 { next = min(next * 2, max(2, spp / 16)) }   // 1回のラウンドを小さく保ち、進捗を細かく出す
        }
        var done = 0                      // これまでに積んだサンプル数 / ピクセル

        // ---- 画素ごとの集計 (適応サンプリング・ノイズ除去で使う) ----
        let count = W * H
        let cnt = UnsafeMutablePointer<Int32>.allocate(capacity: count); cnt.initialize(repeating: 0, count: count)
        let lsum = UnsafeMutablePointer<Float>.allocate(capacity: count); lsum.initialize(repeating: 0, count: count)
        let lsq = UnsafeMutablePointer<Float>.allocate(capacity: count); lsq.initialize(repeating: 0, count: count)
        let activeFlags = UnsafeMutablePointer<Bool>.allocate(capacity: count); activeFlags.initialize(repeating: true, count: count)
        defer { cnt.deallocate(); lsum.deallocate(); lsq.deallocate(); activeFlags.deallocate() }
        let adaptive = options.adaptive && quality == .full
        let sampler = AdaptiveSampler(width: W, height: H)
        let aux: DenoiseAux? = (options.denoise && quality != .preview) ? computeAux(world: world, camera: camera, W: W, H: H) : nil

        /// 画素ごとの平均 (リニアな色)
        func linearImage() -> [SIMD3<Float>] {
            (0..<count).map { i in
                let c = acc[i] / Double(max(Int(cnt[i]), 1))
                return SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
            }
        }
        func variances() -> [Float] {
            (0..<count).map { i in
                let n = Float(max(cnt[i], 1)), m = lsum[i] / n
                return max(0, lsq[i] / n - m * m) / n
            }
        }
        func makeImage(final: Bool) -> NSImage? {
            guard done > 0 else { return nil }
            var lin = linearImage()
            if final, let a = aux {
                lin = Denoiser.denoise(color: lin, aux: a, variance: variances(), width: W, height: H)
            }
            return PathTracingEngine.makeImage(linear: lin, width: W, height: H, settings: settings)
        }

        for n in schedule {                // n = このラウンドで撮るサンプル数
            if isCancelled { break }

            // ラウンドの途中でも進捗バーが動くよう、完了したタイル数を数える (複数スレッドから更新するのでロック)
            let counter = TileCounter()
            let baseDone = done
            await parallelFor(tileCount) { [self] ti in
                let x0 = (ti % tilesX) * tile, y0 = (ti / tilesX) * tile
                for y in y0..<min(y0 + tile, H) {
                    if self.isCancelled { return }
                    for x in x0..<min(x0 + tile, W) {
                        let i = y * W + x
                        if adaptive && !activeFlags[i] { continue }      // 収束済みの画素は飛ばす
                        var sum = Vec3.zero
                        var ls: Float = 0, lq: Float = 0
                        for _ in 0..<n {
                            let u = (Double(x) + Rand.double()) / Double(W)
                            let v = (Double(y) + Rand.double()) / Double(H)
                            var c = pathTracer.Li(ray: camera.getRay(s: u, t: 1 - v), world: world)
                            if !(c.x.isFinite && c.y.isFinite && c.z.isFinite) { c = .zero }   // 計算の破綻を除く
                            sum = sum + c
                            let l = Float(0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z)
                            ls += l; lq += l * l
                        }
                        acc[i] = acc[i] + sum                 // 自分のタイルのピクセルだけ書く
                        cnt[i] += Int32(n); lsum[i] += ls; lsq[i] += lq
                    }
                }
                // タイル完了を報告 (0.1秒以上たっていれば進捗だけ通知。画像はラウンド終了時に更新)
                if let finished = counter.tileDone(throttle: 0.1) {
                    let p = (Double(baseDone) + Double(n) * Double(finished) / Double(tileCount)) / Double(spp)
                    DispatchQueue.main.async { self.onProgress?(min(p, 0.999), nil) }
                }
            }
            if isCancelled { break }
            done += n

            // 適応サンプリング: 収束した画素に印を付ける。全部収束したら終わり
            var finishedEarly = false
            if adaptive {
                sampler.load(lumSum: Array(UnsafeBufferPointer(start: lsum, count: count)),
                             lumSq: Array(UnsafeBufferPointer(start: lsq, count: count)),
                             count: Array(UnsafeBufferPointer(start: cnt, count: count)))
                let remaining = sampler.updateActive()
                for i in 0..<count { activeFlags[i] = sampler.active[i] }
                finishedEarly = remaining == 0
            }

            let progress = finishedEarly ? 1.0 : Double(done) / Double(spp)
            let img = makeImage(final: false)
            await MainActor.run { [progress, img] in
                self.onProgress?(progress, img)
            }
            if finishedEarly { break }
        }
        if adaptive {
            let skipped = (0..<count).filter { Int(cnt[$0]) < done }.count
            onLog?(String(format: loc("   適応サンプリング: %.0f%% の画素を早めに打ち切り"), Double(skipped) / Double(max(count, 1)) * 100))
        }
        return makeImage(final: true)
    }

    /// 0..<count の番号を全コアに分けて実行し、終わるまで待つ。
    /// concurrentPerform は呼び出し側をブロックするので、専用キューで実行して async から待つ。
    private func parallelFor(_ count: Int, _ body: @escaping (Int) -> Void) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                DispatchQueue.concurrentPerform(iterations: count, execute: body)
                cont.resume()
            }
        }
    }

    // MARK: - Animation to MP4
    func renderAnimationMP4(outputURL: URL, progressCallback: @escaping (Int, Int, Double) -> Void) async throws {
        guard let anim = sceneLoader.animation else { return }
        let settings = sceneLoader.settings
        let fps = anim.fps
        let startTime = anim.startTime ?? 0
        let endTime   = anim.endTime ?? anim.duration
        let totalFrames = Int((endTime - startTime) * fps)

        let exporter = MP4Exporter(
            outputURL: outputURL,
            width: settings.width,
            height: settings.height,
            fps: fps)
        try exporter.start()

        for frameIdx in 0..<totalFrames {
            if isCancelled { break }
            let time = startTime + Double(frameIdx) / fps

            // Render frame
            if let image = await renderFrame(at: time, quality: .full) {
                try exporter.appendFrame(image)
                let progress = Double(frameIdx + 1) / Double(totalFrames)
                progressCallback(frameIdx + 1, totalFrames, progress)
            }
        }

        let _ = try await exporter.finish()
    }

    // MARK: - Animation to PNG sequence
    func renderAnimationPNG(outputDir: URL, progressCallback: @escaping (Int, Int) -> Void) async {
        guard let anim = sceneLoader.animation else { return }
        let fps = anim.fps
        let startTime = anim.startTime ?? 0
        let endTime   = anim.endTime ?? anim.duration
        let totalFrames = Int((endTime - startTime) * fps)

        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        for frameIdx in 0..<totalFrames {
            if isCancelled { break }
            let time = startTime + Double(frameIdx) / fps
            if let image = await renderFrame(at: time, quality: .full) {
                let url = outputDir.appendingPathComponent(String(format: "frame_%04d.png", frameIdx))
                savePNG(image: image, to: url)
                progressCallback(frameIdx + 1, totalFrames)
            }
        }
    }

    func cancel() { isCancelled = true }

    /// リニアな色の配列を、トーンマップ・ガンマ補正して画像にする (CPU / GPU 共通)
    static func makeImage(linear lin: [SIMD3<Float>], width W: Int, height H: Int, settings: RenderSettings) -> NSImage? {
        let toneMap: ToneMapping
        switch settings.toneMapping {
        case "reinhard": toneMap = .reinhard
        case "aces": toneMap = .aces
        default: toneMap = .none
        }
        var buffer = PixelBuffer(width: W, height: H)
        for y in 0..<H {
            for x in 0..<W {
                let l = lin[y * W + x]
                var c = Vec3(Double(l.x), Double(l.y), Double(l.z))
                if !(c.x.isFinite && c.y.isFinite && c.z.isFinite) { c = .zero }
                c = toneMap.apply(c)
                c = applyGamma(c, gamma: settings.gamma)
                buffer.setPixel(x: x, y: y, color: c.clamped)
            }
        }
        return makeNSImage(from: &buffer)
    }

    /// ノイズ除去用の補助情報: 画素の中心から 1 本ずつ光線を出し、最初に当たった
    /// 「つや消しの面」の 地の色・向き・距離 を記録する。鏡やガラスは、その先に映る物を見る。
    private func computeAux(world: World, camera: Camera, W: Int, H: Int) -> DenoiseAux {
        var alb = [SIMD3<Float>](repeating: SIMD3(1, 1, 1), count: W * H)
        var nrm = [SIMD3<Float>](repeating: .zero, count: W * H)
        var dep = [Float](repeating: .infinity, count: W * H)
        func f3(_ v: Vec3) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }
        alb.withUnsafeMutableBufferPointer { a in
        nrm.withUnsafeMutableBufferPointer { nb in
        dep.withUnsafeMutableBufferPointer { d in
            DispatchQueue.concurrentPerform(iterations: H) { y in
                for x in 0..<W {
                    let i = y * W + x
                    var ray = camera.getRay(s: (Double(x) + 0.5) / Double(W), t: 1 - (Double(y) + 0.5) / Double(H))
                    var tint = Vec3(1, 1, 1)
                    var dist = 0.0
                    for _ in 0..<4 {
                        guard let h = world.hit(ray, tMin: 1e-4, tMax: .infinity), let m = h.material else { break }
                        dist += h.t * ray.direction.length
                        let dir = ray.direction.normalized
                        // 鏡・ガラスは素通りして、その先を補助情報にする
                        var through: Vec3? = nil
                        if let metal = m as? MetalMaterial, metal.fuzz < 0.15 {
                            through = dir.reflect(normal: h.normal); tint = tint * metal.albedo(u: h.u, v: h.v, point: h.point)
                        } else if let glass = m as? DielectricMaterial {
                            let eta = h.frontFace ? 1 / glass.ior : glass.ior
                            through = dir.refract(normal: h.normal, ni_over_nt: eta) ?? dir.reflect(normal: h.normal)
                            tint = tint * glass.color
                        } else if let g = m as? GLTFMaterial {
                            let mr = g.metallicRoughness(h.u, h.v)
                            if g.transmission > 0.5 {
                                through = dir.refract(normal: h.normal, ni_over_nt: h.frontFace ? 1 / g.ior : g.ior) ?? dir.reflect(normal: h.normal)
                            } else if mr.metal > 0.8 && mr.rough < 0.15 {
                                through = dir.reflect(normal: h.normal)
                                tint = tint * g.albedo(u: h.u, v: h.v, point: h.point)
                            }
                        }
                        if let t = through {
                            ray = Ray(origin: h.point, direction: t)
                            continue
                        }
                        let albedo = m is EmissiveMaterial ? Vec3(1, 1, 1) : m.albedo(u: h.u, v: h.v, point: h.point)
                        a[i] = f3(tint * albedo)
                        nb[i] = f3(h.normal)
                        d[i] = Float(dist)
                        break
                    }
                }
            }
        }}}
        return DenoiseAux(albedo: alb, normal: nrm, depth: dep)
    }

    private func parseToneMap(_ s: String) -> ToneMapping {
        switch s {
        case "reinhard": return .reinhard
        case "aces":     return .aces
        default:         return .none
        }
    }
}


/// 完了したタイル数を数える小さなクラス。複数スレッドから呼ばれるので NSLock で守る。
/// tileDone は、前回の通知から throttle 秒以上たっているときだけ「完了数」を返す (通知の出しすぎ防止)。
final class TileCounter {
    private let lock = NSLock()
    private var count = 0
    private var lastReport = Date.distantPast

    func tileDone(throttle: TimeInterval) -> Int? {
        lock.lock(); defer { lock.unlock() }
        count += 1
        let now = Date()
        if now.timeIntervalSince(lastReport) >= throttle {
            lastReport = now
            return count
        }
        return nil
    }
}
