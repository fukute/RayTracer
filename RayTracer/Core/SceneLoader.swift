import Foundation
import simd

// MARK: - Scene Loader
final class SceneLoader {
    var sceneFile: SceneFile
    var world: World
    var camera: CameraConfig
    var lights: [Light]
    var settings: RenderSettings
    var animation: AnimationConfig?
    var skybox: SkyboxConfig?
    var basePath: String
    /// 材質名 → 材質。ボクセルのパレットなど、オブジェクト生成中に名前で材質を引くために保持する
    private var materialTable: [String: Material] = [:]
    /// 時刻ごとに作り直す必要のない重いもの (材質・メッシュ・ボクセル・SDFなど) を使い回す。
    /// アニメーションの全フレーム、プレビュー、フルレンダリングで毎回ファイルを読み直したり
    /// 構造を組み直したりすると、開始までの待ち時間が長くなるため。
    private var shapeCache: [Int: Hittable] = [:]

    /// GPU / SceneKit 用: 読み込み済みの重い形 (メッシュ・SDF など) と材質を取り出す
    func cachedShape(_ index: Int) -> Hittable? { shapeCache[index] }
    /// glTF のアニメーションで形が時刻ごとに変わる物体 (番号 → アニメーションの長さ)
    private(set) var timeVarying: [Int: Double] = [:]
    /// 時刻ごとに作った形 (同じ時刻を何度も描くとき用。最後の 1 つだけ覚える)
    private var timeShapeCache: [Int: (time: Double, shape: Hittable)] = [:]
    private let shapeLock = NSLock()
    var hasTimeVaryingShapes: Bool { !timeVarying.isEmpty }
    /// 動きのある glTF (読み込み結果・置き方・設定・長さ[秒])
    private var animatedAssets: [(asset: GLTFAsset, transform: Transform, config: MeshConfig, duration: Double)] = []
    /// ファイルのカメラに置き換えたので、カメラの動きを作り直す必要がある
    private var cameraNeedsOrbit = false
    func isTimeVarying(_ index: Int) -> Bool { timeVarying[index] != nil }

    /// 物体 index の時刻 time の形 (動かない物は cachedShape と同じ)
    func shape(_ index: Int, at time: Double) -> Hittable? {
        guard timeVarying[index] != nil, time != 0 else { return cachedShape(index) }
        shapeLock.lock()
        if let c = timeShapeCache[index], c.time == time { shapeLock.unlock(); return c.shape }
        shapeLock.unlock()
        let o = sceneFile.objects[index]
        guard let mc = o.mesh, let mat = materialTable[o.material],
              let sh = MeshBuilder.build(mc, basePath: basePath, material: mat, time: time) else { return nil }
        shapeLock.lock(); timeShapeCache[index] = (time, sh); shapeLock.unlock()
        return sh
    }
    func material(named name: String) -> Material? { materialTable[name] }
    /// glTF から読み取った光源・カメラ (読み込み後にシーンへ反映する)
    private var pendingExtras: [(extras: GLTFLoader.Extras, transform: Transform, config: MeshConfig)] = []
    private static let cacheableTypes: Set<String> =
        ["mesh", "voxel", "sierpinski", "gear", "cubeframe", "holedcube", "sdf", "cone"]

    /// ファイルから読み込む (従来の入口)
    convenience init(from url: URL, overlay: AnimClip? = nil, hideFloors: Bool = false) throws {
        let data = try Data(contentsOf: url)
        let file = try JSONDecoder().decode(SceneFile.self, from: data)
        self.init(scene: file, basePath: url.deletingLastPathComponent().path, overlay: overlay, hideFloors: hideFloors)
    }

    /// メモリ上の SceneFile から作る (エディタからレンダリングするときの入口)
    /// - Parameter overlay: 読み込んだ後に付ける動き (メイン画面で追加した動き。リロードしても消えないように)
    init(scene: SceneFile, basePath: String, overlay: AnimClip? = nil, hideFloors: Bool = false) {
        var scene = scene
        if hideFloors { CameraWork.hideFloors(&scene) }       // 全方向のカメラワーク用に床を隠す
        sceneFile = scene
        world = World()
        camera = sceneFile.camera
        settings = sceneFile.settings
        animation = sceneFile.animation
        skybox = sceneFile.skybox
        self.basePath = basePath
        TextureCache.shared.setBasePath(basePath)

        // Build lights
        lights = LightFactory.makeLights(from: sceneFile.lights)

        // Build materials
        var materials: [String: Material] = [:]
        for (key, matConfig) in sceneFile.materials {
            materials[key] = MaterialFactory.make(config: matConfig, basePath: basePath)
        }

        materialTable = materials

        // Build objects
        for (index, objConfig) in sceneFile.objects.enumerated() {
            guard objConfig.visible != false else { continue }
            guard let mat = materials[objConfig.material] else {
                print("⚠️ Material not found: \(objConfig.material)")
                continue
            }

            let transform = AnimEval.transform(of: objConfig, at: 0)
            if let mc = objConfig.mesh, objConfig.type == "mesh",
               let a = MeshBuilder.animatedGLTF(mc, basePath: basePath, material: mat) {
                let d = a.duration / max(a.speed, 1e-6)
                // 形が動くときだけ時刻ごとに作り直す (カメラだけ動く glTF なら形は使い回す)
                if a.meshAnimated { timeVarying[index] = d }
                animatedAssets.append((a, transform, mc, d))
            }
            if let hittable = makeObject(config: objConfig, material: mat, transform: transform, index: index, time: 0) {
                world.add(hittable)
            }
        }
        world.buildBVH()
        applyFileExtras()
        setupAnimationAfterLoad(overlay: overlay)
    }

    /// 読み込みの後の動きの準備:
    ///   1) glTF のカメラが動くなら、その動きをシーンのカメラのキーにする
    ///   2) ファイルのカメラに置き換えたシーンの「カメラ一周」は、新しいカメラのまわりで作り直す
    ///   3) glTF の動きの長さにアニメーションの長さを合わせる
    ///   4) メイン画面で追加した動き (overlay) を付ける
    private func setupAnimationAfterLoad(overlay: AnimClip?) {
        let longest = animatedAssets.map { $0.duration }.max()
        var cameraFromFile = false
        for item in animatedAssets where item.config.useFileCamera == true && item.asset.cameraAnimated {
            let m = item.transform.matrix
            let fps = sceneFile.animation?.fps ?? 24
            let dist = max(0.1, (sceneFile.camera.targetVec - sceneFile.camera.posVec).length)
            let n = max(2, Int((item.duration * fps).rounded()))
            var keys: [CameraKeyframe] = []
            for k in 0...n {
                let t = item.duration * Double(k) / Double(n)
                guard let pose = item.asset.cameraPose(at: t) else { continue }
                let p = transformPoint(pose.position, by: m)
                let d4 = m * SIMD4<Double>(pose.forward.x, pose.forward.y, pose.forward.z, 0)
                var f = Vec3(d4.x, d4.y, d4.z)
                f = f.lengthSquared > 1e-18 ? f.normalized : Vec3(0, 0, -1)
                let g = p + f * dist
                keys.append(CameraKeyframe(time: t, position: [p.x, p.y, p.z], target: [g.x, g.y, g.z]))
            }
            if keys.count >= 2 {
                sceneFile.camera.animation = CameraAnimConfig(keyframes: keys, interpolation: "linear")
                cameraFromFile = true
                print(loc("📷 glTF のカメラの動きを使用"))
            }
            break
        }
        // 動く glTF があれば、その長さに合わせる (お試しシーンの 6 秒の一周などより優先)
        if let longest = longest, longest > 0, sceneFile.animation == nil || cameraNeedsOrbit || cameraFromFile {
            sceneFile.animation = AnimationConfig(duration: longest, fps: sceneFile.animation?.fps ?? 24,
                                                  startTime: 0, endTime: longest, outputFormat: "mp4", outputPath: nil)
            print(String(format: loc("🎞 glTF のアニメーションを再生します (%.2f 秒)"), longest))
        }
        if cameraNeedsOrbit && !cameraFromFile {
            // ファイルのカメラの位置から、注視点のまわりを一周 (アニメーションの書き出しが消えないように)
            let dur = sceneFile.animation?.duration ?? 6
            CameraWork.apply(.orbit, to: &sceneFile, duration: dur, fps: sceneFile.animation?.fps ?? 24, spin: false)
        }
        if let ov = overlay, !ov.isEmpty {
            let r = ov.apply(to: &sceneFile)
            print(loc("🎞 追加した動きを付けました: \(r.applied) 個") + (r.missing.isEmpty ? "" : loc(" (見つからない: \(r.missing.joined(separator: ", ")))")))
        }
        camera = sceneFile.camera
        animation = sceneFile.animation
    }

    /// glTF ファイル内の光源・カメラをシーンに反映する (MeshConfig の useFileLights / useFileCamera)
    private func applyFileExtras() {
        for item in pendingExtras {
            let m = item.transform.matrix
            func dir(_ v: Vec3) -> Vec3 {
                let d = m * SIMD4<Double>(v.x, v.y, v.z, 0)
                let r = Vec3(d.x, d.y, d.z)
                return r.lengthSquared > 1e-18 ? r.normalized : Vec3(0, -1, 0)
            }
            if item.config.useFileLights == true && !item.extras.lights.isEmpty {
                var ls = sceneFile.lights.filter { $0.type == "ambient" }
                for l in item.extras.lights {
                    var i = l.intensity
                    // Blender 等の書き出しは物理単位 (lux / カンデラ) なので、このレンダラの目安に換算
                    if l.type == "directional" && i > 20 { i /= 683 }
                    if l.type != "directional" && i > 200 { i /= 54.35 }
                    let p = transformPoint(l.position, by: m), d = dir(l.direction)
                    let type = l.type == "spot" ? "spot" : (l.type == "directional" ? "directional" : "point")
                    ls.append(LightConfig(type: type, position: [p.x, p.y, p.z], direction: [d.x, d.y, d.z],
                                          color: [l.color.x, l.color.y, l.color.z], intensity: i,
                                          radius: type == "directional" ? 0.04 : 0.02,
                                          spotAngle: l.outerConeDegrees, spotFalloff: 8, castShadows: true))
                }
                sceneFile.lights = ls
                lights = LightFactory.makeLights(from: ls)
                print(loc("💡 glTF の光源を使用: \(item.extras.lights.count) 個"))
            }
            if item.config.useFileCamera == true, let c = item.extras.camera {
                let hadCameraAnimation = sceneFile.camera.animation != nil
                let p = transformPoint(c.position, by: m), f = dir(c.forward)
                let center = transformPoint(item.extras.modelCenter, by: m)
                let dist = max(0.1, (center - p).length)
                let t = p + f * dist
                sceneFile.camera = CameraConfig(position: [p.x, p.y, p.z], target: [t.x, t.y, t.z], up: [0, 1, 0],
                                                fov: c.yfovDegrees, aperture: 0, focusDistance: nil, animation: nil)
                camera = sceneFile.camera
                // 元のカメラに動き (お試しシーンの一周など) があったなら、新しいカメラのまわりで作り直す
                if hadCameraAnimation { cameraNeedsOrbit = true }
                print(loc("📷 glTF のカメラを使用"))
            }
        }
        pendingExtras.removeAll()
    }

    // MARK: - Build world for specific animation time
    func buildWorld(at time: Double) -> (World, Camera) {
        let newWorld = World()
        // 材質は init で作ったものを使い回す (テクスチャの再読み込みを避ける)
        let materials = materialTable
        for (index, objConfig) in sceneFile.objects.enumerated() {
            guard objConfig.visible != false else { continue }
            guard let mat = materials[objConfig.material] else { continue }
            let transform = AnimEval.transform(of: objConfig, at: time)
            if let hittable = makeObject(config: objConfig, material: mat, transform: transform, index: index, time: time) {
                newWorld.add(hittable)
            }
        }
        newWorld.buildBVH()

        let aspect = Double(settings.width) / Double(settings.height)
        let cam = Camera(config: sceneFile.camera, aspectRatio: aspect, time: time)
        return (newWorld, cam)
    }

    // MARK: - Object Factory
    private func makeObject(config: ObjectConfig, material: Material, transform: Transform, index: Int,
                            time: Double = 0) -> Hittable? {
        // glTF のアニメーションで形が変わる物体は、時刻ごとのポーズで作る
        if timeVarying[index] != nil, time != 0 {
            guard let sh = shape(index, at: time) else { return nil }
            return wrap(sh, transform)
        }
        // 形そのものは時刻で変わらない (動くのは transform だけ) ので、重い形はキャッシュから取る
        if Self.cacheableTypes.contains(config.type), let cached = shapeCache[index] {
            return wrap(cached, transform)
        }
        let inner: Hittable?
        switch config.type {
        case "sphere":
            let r = config.radius ?? 1.0
            inner = Sphere(center: .zero, radius: r, material: material)

        case "box":
            let s = config.size ?? [2, 2, 2]
            let half = Vec3(s[0]/2, s[1]/2, s[2]/2)
            inner = Box(min: -half, max: half, material: material)

        case "plane":
            let n = config.normal.map { Vec3($0[0], $0[1], $0[2]) } ?? Vec3(0,1,0)
            return Plane(point: transform.position, normal: n, material: material)

        case "cylinder":
            let r = config.radius ?? 1.0
            let h = config.height ?? 2.0
            inner = Cylinder(center: Vec3(0, -h/2, 0), radius: r, height: h, material: material)

        case "torus":
            let majorR = config.radius ?? 1.0
            let minorR = config.innerRadius ?? 0.3
            inner = Torus(center: .zero, majorR: majorR, minorR: minorR, material: material)

        case "cone":
            // 円錐は三角形メッシュで表す (以前は円柱で代用していた)。GPU 版と同じ形になる
            let r = Float(config.radius ?? 1.0), h = Float(config.height ?? 2.0)
            inner = Tessellator.cone(r: r, h: h, detail: 48).makeTriangleMesh(material: material)

        case "sierpinski":
            // radius = 1辺の長さ, levels = 再帰の深さ (底面が y=0 に乗る)
            inner = ShapeBuilder.sierpinski(edge: config.radius ?? 2.0, levels: config.levels ?? 3, material: material)

        case "cubeframe":
            // size[0] = 1辺の長さ, innerRadius = 棒の太さ(半径)
            inner = ShapeBuilder.cubeFrame(size: config.size?.first ?? 2.0, bar: config.innerRadius ?? 0.12, material: material)

        case "sdf":
            // 形の式 (config.sdf) をスフィアトレーシングで描く。bounds = 描画範囲の半サイズ
            guard let root = config.sdf else { print(loc("⚠️ sdf: 式 (sdf) がありません")); return nil }
            let b = config.bounds ?? [2, 2, 2]
            let half = b.count >= 3 ? Vec3(b[0], b[1], b[2]) : Vec3(2, 2, 2)
            inner = SDFObject(root: root, half: half, stepScale: config.stepScale ?? 0.7, material: material)

        case "voxel":
            guard let vc = config.voxels else { print(loc("⚠️ voxel: voxels がありません")); return nil }
            inner = VoxelBuilder.build(vc, materials: materialTable, fallback: material)

        case "mesh":
            guard let mc = config.mesh else { print(loc("⚠️ mesh: mesh.file がありません")); return nil }
            inner = MeshBuilder.build(mc, basePath: basePath, material: material) { [weak self] ex in
                self?.pendingExtras.append((ex, transform, mc))
            }

        case "holedcube":
            // size[0] = 1辺, innerRadius = 穴の球の半径 (既定は 1辺の 0.42 倍)
            let size = config.size?.first ?? 2.0
            inner = HoledCube(size: size, holeRadius: config.innerRadius ?? size * 0.42, material: material)

        case "gear":
            // radius = 輪の半径, innerRadius = 管の半径, levels = 歯の数
            inner = ShapeBuilder.gear(radius: config.radius ?? 0.6, tube: config.innerRadius ?? 0.25,
                                      teeth: config.levels ?? 36, material: material)

        default:
            print("⚠️ Unknown object type: \(config.type)")
            return nil
        }

        guard let obj = inner else { return nil }
        if Self.cacheableTypes.contains(config.type) { shapeCache[index] = obj }
        return wrap(obj, transform)
    }

    /// 位置・回転・拡大がある場合だけ TransformedObject で包む
    private func wrap(_ obj: Hittable, _ transform: Transform) -> Hittable {
        let isIdentity = transform.position == .zero
            && transform.rotation == .zero
            && transform.scale == Vec3(1,1,1)
        return isIdentity ? obj : TransformedObject(obj, transform: transform)
    }
}
