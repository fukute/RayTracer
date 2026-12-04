import Foundation
import AppKit
import Combine

// MARK: - Render State
enum RenderState: Equatable {
    case idle
    case loading
    case previewing
    case rendering(progress: Double)
    case renderingAnimation(frame: Int, total: Int, progress: Double)
    case done
    case error(String)

    static func == (lhs: RenderState, rhs: RenderState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.loading, .loading), (.previewing, .previewing), (.done, .done): return true
        case (.rendering(let a), .rendering(let b)): return a == b
        case (.renderingAnimation(let a,let b,let c), .renderingAnimation(let d,let e,let f)): return a==d&&b==e&&c==f
        case (.error(let a), .error(let b)): return a == b
        default: return false
        }
    }
}

// MARK: - Export Format
enum ExportFormat: String, CaseIterable {
    case mp4           = "MP4 動画"
    case pngSequence   = "PNG シーケンス"
    case gif           = "GIF アニメーション"
    case gltf          = "glTF / GLB (動き付き)"

    var icon: String {
        switch self {
        case .mp4:         return "film.stack"
        case .pngSequence: return "photo.stack"
        case .gif:         return "play.rectangle"
        case .gltf:        return "cube.transparent"
        }
    }
    /// 画像を描かずに、形と動きのデータとして書き出す形式か
    var isData: Bool { self == .gltf }
}

// MARK: - RenderStats
struct RenderStats {
    var totalTime: Double = 0
    var framesRendered: Int = 0
}

// MARK: - RenderViewModel
@MainActor
final class RenderViewModel: ObservableObject {
    @Published var renderState: RenderState = .idle
    @Published var renderedImage: NSImage?
    @Published var sceneLoaded = false
    @Published var currentTime: Double = 0
    @Published var animationDuration: Double = 0
    @Published var fps: Double = 24
    @Published var isPlaying = false
    @Published var renderLog: [String] = []
    @Published var sceneInfo: String = ""
    @Published var exportFormat: ExportFormat = .mp4
    @Published var renderStats: RenderStats = RenderStats()
    // ---- レンダラの選択 (メイン画面の「レンダラ」欄) ----
    @Published var renderBackend: RenderBackend = .cpu

    // ---- リロード用: 最後に開いたシーンの出どころ ----
    /// 最後にファイルから開いたシーン (JSON / 3D モデル)
    @Published private(set) var currentSceneURL: URL?
    /// 最後にエディタから送られたシーン (メモリ上)
    private var lastMemoryScene: (scene: SceneFile, basePath: String, name: String)?
    var canReload: Bool { currentSceneURL != nil || lastMemoryScene != nil }
    /// メイン画面で付けた動き (自動カメラワーク・動きのファイル)。ファイルから開いたシーンに、
    /// リロードしても付け直す (ファイル自体は書き換えないため)
    @Published private(set) var overlay: AnimClip?
    /// メイン画面で「床を隠す」を選んだか (全方向のカメラワーク用。リロードしても保つ)
    @Published private(set) var overlayHidesFloor = false
    /// 読み込み中のシーンに表示中の床 (平面) があるか
    @Published private(set) var sceneHasFloor = false

    /// 開いているシーンを読み込み直す (エディタで保存した変更などを反映する)。現在の時刻は保つ
    func reloadScene() {
        let keepTime = currentTime
        if let url = currentSceneURL {
            log(loc("🔄 リロード: \(url.lastPathComponent)") + (overlay == nil ? "" : loc("  (メイン画面で付けた動きも付け直します)")))
            loadScene(from: url)
        } else if let m = lastMemoryScene {
            log(loc("🔄 リロード: \(m.name)"))
            loadScene(m.scene, basePath: m.basePath, name: m.name)
        } else {
            return
        }
        currentTime = keepTime
    }
    /// ノイズ除去 (少ないサンプル数でもきれいに)
    @Published var denoise = true
    /// 適応サンプリング (収束した画素は早めに打ち切る)
    @Published var adaptive = true

    /// エンジンに選択中の設定を渡す
    private func configure(_ eng: PathTracingEngine) {
        eng.options = RenderOptions(backend: renderBackend, denoise: denoise, adaptive: adaptive)
        eng.onLog = { [weak self] m in Task { @MainActor [weak self] in self?.log(m) } }
        var parts = [renderBackend.localizedName]
        if denoise { parts.append(loc("ノイズ除去")) }
        if adaptive && renderBackend != .sceneKit { parts.append(loc("適応サンプリング")) }
        log(loc("   レンダラ: ") + parts.joined(separator: " + "))
    }

    private var sceneLoader: SceneLoader?
    private var engine: PathTracingEngine?
    private var renderTask: Task<Void, Never>?
    private var playTimer: Timer?
    private var renderStartTime: Date?

    // MARK: - Load Scene
    /// JSON ファイルから読み込む
    func loadScene(from url: URL) {
        // 別のファイルを開いたら、前のシーン用に付けた動きは外す (同じファイルの開き直し・リロードでは残す)
        if currentSceneURL?.standardizedFileURL != url.standardizedFileURL { overlay = nil; overlayHidesFloor = false }
        currentSceneURL = url
        lastMemoryScene = nil
        // 3D モデル (glTF / GLB / OBJ / STL) を直接開いた場合は、床・光源・カメラ付きのシーンに置く
        if ModelScene.modelExtensions.contains(url.pathExtension.lowercased()) {
            guard let scene = ModelScene.make(modelFile: url.lastPathComponent, name: url.deletingPathExtension().lastPathComponent) else {
                renderState = .error(loc("モデル用シーンを作れません"))
                return
            }
            log(loc("📦 3Dモデルを開きます: \(url.lastPathComponent) (読み込みに数秒かかることがあります)"))
            loadScene(scene, basePath: url.deletingLastPathComponent().path, name: url.lastPathComponent,
                      overlay: overlay, hideFloors: overlayHidesFloor)
            return
        }
        renderState = .loading
        renderTask?.cancel()
        let ov = overlay, hide = overlayHidesFloor
        renderTask = Task {
            do {
                // シーン内の大きなモデルの読み込みで画面が固まらないよう、別スレッドで読む
                let loader = try await Task.detached(priority: .userInitiated) {
                    try SceneLoader(from: url, overlay: ov, hideFloors: hide)
                }.value
                await install(loader, name: url.lastPathComponent)
            } catch {
                renderState = .error(error.localizedDescription)
                log(loc("❌ 読み込みエラー: \(error.localizedDescription)"))
            }
        }
    }

    /// エディタで編集中のシーン (メモリ上) を、そのままレンダラへ渡す。
    /// basePath はテクスチャの相対パスを解決する基準フォルダ。
    func loadScene(_ scene: SceneFile, basePath: String, name: String, overlay ov: AnimClip? = nil,
                   hideFloors: Bool = false) {
        // 3D モデルを直接開いた場合 (currentSceneURL あり) 以外は、エディタからのシーンとして覚えておく
        if currentSceneURL == nil || !ModelScene.modelExtensions.contains(currentSceneURL!.pathExtension.lowercased()) {
            currentSceneURL = nil
            lastMemoryScene = (scene, basePath, name)
        }
        renderState = .loading
        renderTask?.cancel()
        renderTask = Task {
            // 大きなモデルの読み込み (BVH 構築・テクスチャ展開) は時間がかかるので、
            // 画面 (メインスレッド) を止めないよう別スレッドで行う
            let loader = await Task.detached(priority: .userInitiated) {
                SceneLoader(scene: scene, basePath: basePath, overlay: ov, hideFloors: hideFloors)
            }.value
            await install(loader, name: name)
        }
    }

    /// 読み込んだ SceneLoader を採用して、情報表示とプレビューを行う (共通処理)
    private func install(_ loader: SceneLoader, name: String) async {
        haltPlayback()
        self.sceneLoader = loader
        self.sceneHasFloor = CameraWork.floorHeight(loader.sceneFile) != nil
        self.animationDuration = loader.animation?.duration ?? 0
        self.fps = loader.animation?.fps ?? 24
        self.sceneLoaded = true
        self.buildSceneInfo(loader)

        log(loc("✅ シーン読み込み完了: \(name)"))
        log(loc("   オブジェクト: \(loader.sceneFile.objects.count)個 / マテリアル: \(loader.sceneFile.materials.count)個"))
        log(loc("   光源: \(loader.sceneFile.lights.count)個"))
        log(loc("   解像度: \(loader.settings.width)×\(loader.settings.height), SPP: \(loader.settings.samplesPerPixel)"))
        if loader.animation != nil {
            log(loc("   アニメーション: \(String(format: "%.1f", animationDuration))秒 @ \(Int(fps))fps"))
        }
        renderState = .idle
        await renderPreview()
    }

    // MARK: - Preview (fast)
    func renderPreview() async {
        guard let loader = sceneLoader else { return }
        guard case .idle = renderState else { return }
        renderState = .previewing
        let eng = PathTracingEngine(sceneLoader: loader)
        engine = eng
        if let img = await eng.renderFrame(at: currentTime, quality: .preview) {
            renderedImage = img
        }
        if case .previewing = renderState { renderState = .idle }
    }

    // MARK: - Medium Preview
    func renderMedium() {
        guard let loader = sceneLoader else { return }
        cancelRender()
        renderTask = Task {
            renderState = .previewing
            let eng = PathTracingEngine(sceneLoader: loader)
            engine = eng
            configure(eng)
            eng.onProgress = { [weak self] progress, img in
                Task { @MainActor [weak self] in
                    self?.renderState = .rendering(progress: progress)
                    if let img { self?.renderedImage = img }
                }
            }
            if let img = await eng.renderFrame(at: currentTime, quality: .medium) {
                renderedImage = img
            }
            renderState = .done
            log(loc("✅ ミディアムレンダリング完了"))
        }
    }

    // MARK: - Full Path Traced Render
    func startRender() {
        guard let loader = sceneLoader else { return }
        cancelRender()
        renderTask = Task {
            let eng = PathTracingEngine(sceneLoader: loader)
            engine = eng
            configure(eng)
            renderStartTime = Date()
            log(loc("🎨 パストレーシング開始 (t=\(String(format: "%.2f", currentTime))s, SPP=\(loader.settings.samplesPerPixel))"))

            eng.onProgress = { [weak self] progress, img in
                Task { @MainActor [weak self] in
                    self?.renderState = .rendering(progress: progress)
                    if let img { self?.renderedImage = img }
                }
            }

            if let img = await eng.renderFrame(at: currentTime, quality: .full) {
                renderedImage = img
                renderState = .done
                if let start = renderStartTime {
                    let elapsed = Date().timeIntervalSince(start)
                    renderStats.totalTime = elapsed
                    log(loc("✅ レンダリング完了！ (\(String(format: "%.1f", elapsed))秒)"))
                }
            }
        }
    }

    // MARK: - Animation Render
    func startAnimationRender(outputURL: URL, format: ExportFormat) {
        guard let loader = sceneLoader else { return }
        cancelRender()
        renderTask = Task {
            let eng = PathTracingEngine(sceneLoader: loader)
            engine = eng
            configure(eng)
            renderStartTime = Date()
            let totalFrames = Int(animationDuration * fps)
            log(loc("🎬 アニメーション書き出し開始"))
            log(loc("   形式: \(format.localizedName) | フレーム数: \(totalFrames) | \(String(format: "%.1f", animationDuration))秒"))
            log(loc("   出力: \(outputURL.lastPathComponent)"))
            // 書き出し中も、描いているフレームの途中経過を画面に表示する
            eng.onProgress = { [weak self] _, img in
                guard let img else { return }
                Task { @MainActor [weak self] in self?.renderedImage = img }
            }

            do {
                switch format {
                case .gltf:
                    // 絵は描かずに、形・材質・光源・カメラ・動きを glTF に書き出す
                    let report = try await Task.detached(priority: .userInitiated) {
                        try SceneExporter.export(loader: loader, to: outputURL)
                    }.value
                    log(loc("✅ 動き付き glTF 書き出し完了: \(outputURL.lastPathComponent)"))
                    log(loc("   物体 \(report.objects) 個 / 動く対象 \(report.animatedTargets) 個"))
                    for n in report.notes { log("   ℹ️ \(n)") }
                    if !report.skipped.isEmpty { log(loc("   ⚠️ 三角形にできず省略: ") + report.skipped.joined(separator: ", ")) }

                case .mp4:
                    try await eng.renderAnimationMP4(outputURL: outputURL) { [weak self] frame, total, progress in
                        Task { @MainActor [weak self] in
                            self?.renderState = .renderingAnimation(frame: frame, total: total, progress: progress)
                            self?.renderStats.framesRendered = frame
                            if frame % 5 == 0 || frame == total {
                                self?.log(loc("   フレーム \(frame)/\(total) 完了"))
                            }
                        }
                    }
                    log(loc("✅ MP4 書き出し完了: \(outputURL.lastPathComponent)"))

                case .pngSequence:
                    await eng.renderAnimationPNG(outputDir: outputURL) { [weak self] frame, total in
                        Task { @MainActor [weak self] in
                            let p = Double(frame) / Double(total)
                            self?.renderState = .renderingAnimation(frame: frame, total: total, progress: p)
                        }
                    }
                    log(loc("✅ PNG シーケンス書き出し完了: \(outputURL.path)"))

                case .gif:
                    await eng.renderAnimationPNG(outputDir: outputURL) { [weak self] frame, total in
                        Task { @MainActor [weak self] in
                            let p = Double(frame) / Double(total)
                            self?.renderState = .renderingAnimation(frame: frame, total: total, progress: p)
                        }
                    }
                    log(loc("✅ フレーム書き出し完了"))
                    log(loc("   GIF変換コマンド: ffmpeg -r \(Int(fps)) -i frame_%04d.png output.gif"))
                }
            } catch {
                log(loc("❌ エラー: \(error.localizedDescription)"))
                renderState = .error(error.localizedDescription)
                return
            }

            if let start = renderStartTime {
                let elapsed = Date().timeIntervalSince(start)
                log(loc("⏱ 総所要時間: \(String(format: "%.1f", elapsed))秒"))
            }
            renderState = .done
        }
    }

    // MARK: - 動きの自動生成 (カメラワーク)
    /// 「カメラが周りを一周」「物体がその場で回転」と、それらを組み合わせたダイナミックなカメラワークを付ける
    func addCameraWork(_ work: CameraWork, duration: Double, spin: Bool? = nil, fps: Double = 24) {
        guard let loader = sceneLoader else { return }
        var scene = loader.sceneFile
        if work.needsNoFloor, CameraWork.hideFloors(&scene) > 0 {
            overlayHidesFloor = true                     // 下からも見るので床を隠す (リロードしても隠したまま)
            log(loc("   床を隠しました (全方向のカメラワークのため。「付けた動きを外す」で戻ります)"))
        }
        let msg = CameraWork.apply(work, to: &scene, duration: duration, fps: fps, spin: spin)
        log(loc("🎥 動きを自動生成: \(msg)"))
        applyMotion(scene, basePath: loader.basePath, name: loc("アニメーション付きシーン"))
    }

    /// 動きを付けたシーンを読み込み直す。ファイルから開いたシーンなら、動きだけを overlay として覚えて
    /// ファイルから読み直す (リロード・エディタからの再送でも動きが消えないように)
    private func applyMotion(_ scene: SceneFile, basePath: String, name: String) {
        currentTime = 0
        if let url = currentSceneURL {
            var clip = AnimClip.from(scene: scene)
            clip.duration = scene.animation?.duration ?? clip.lastKeyTime
            clip.fps = scene.animation?.fps ?? 24
            overlay = clip
            loadScene(from: url)
        } else {
            loadScene(scene, basePath: basePath, name: name)
        }
    }

    // MARK: - 宇宙戦闘シーンの生成
    func generateSpaceBattle(in dir: URL) {
        log(loc("🚀 宇宙戦闘シーンを生成中… (船のモデルと 12 秒のアニメーション)"))
        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try SpaceBattle.generate(into: dir)
                }.value
                log(loc("✅ 生成しました: \(url.path)"))
                log(loc("   守備側: 要塞星・母艦 3・戦闘機 24 / 攻撃側: 巡洋艦 3・戦闘機 16 / カメラは 4 カット"))
                loadScene(from: url)
            } catch {
                log(loc("❌ 生成エラー: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: - シーンエディタへ渡す
    /// 今レンダラに読み込んでいるシーン (自動生成した動き・glTF のカメラ/光源も反映済み) を、
    /// シーンエディタで編集できる形にして返す。
    ///   ・モデルやテクスチャの相対パスは絶対パスにする (エディタ側で保存場所が変わっても読めるように)
    ///   ・glTF のカメラ・光源はもうシーンに入っているので、読み込み時に置き換えない設定にする
    ///     (置き換えるとエディタで直したカメラの動きが上書きされてしまう)
    func sceneForEditor() -> (scene: SceneFile, name: String)? {
        guard let loader = sceneLoader else { return nil }
        var sc = loader.sceneFile
        let base = loader.basePath
        func absolute(_ path: String) -> String {
            let p = (path as NSString).expandingTildeInPath
            return p.hasPrefix("/") ? p : URL(fileURLWithPath: base).appendingPathComponent(p).standardizedFileURL.path
        }
        for i in sc.objects.indices {
            guard var mc = sc.objects[i].mesh else { continue }
            mc.file = absolute(mc.file)
            if mc.useFileCamera == true { mc.useFileCamera = false }
            if mc.useFileLights == true { mc.useFileLights = false }
            sc.objects[i].mesh = mc
        }
        for key in Array(sc.materials.keys) {
            guard var m = sc.materials[key] else { continue }
            if var t = m.texture { t.file = absolute(t.file); m.texture = t }
            if var t = m.normalMap { t.file = absolute(t.file); m.normalMap = t }
            if var t = m.roughnessMap { t.file = absolute(t.file); m.roughnessMap = t }
            sc.materials[key] = m
        }
        if let f = sc.skybox?.file { sc.skybox?.file = absolute(f) }
        let name = currentSceneURL?.deletingPathExtension().lastPathComponent ?? lastMemoryScene?.name ?? "scene"
        return (sc, name)
    }

    /// メイン画面で付けた動きを外して、ファイルの動きに戻す
    func clearOverlay() {
        guard overlay != nil || overlayHidesFloor else { return }
        overlay = nil
        overlayHidesFloor = false
        log(loc("↩︎ メイン画面で付けた動きを外しました"))
        reloadScene()
    }

    // MARK: - 動き (アニメーション) を別ファイルで読み書き
    /// 今のシーンの動きを保存 (.json = このアプリの形式 / .glb, .gltf = glTF の animations)
    func saveAnimation(to url: URL) {
        guard let loader = sceneLoader else { return }
        var clip = AnimClip.from(scene: loader.sceneFile)
        guard !clip.isEmpty else { log(loc("⚠️ このシーンには保存する動きがありません")); return }
        clip.name = url.deletingPathExtension().deletingPathExtension().lastPathComponent
        do {
            try AnimationFile.save(clip, to: url)
            log(loc("💾 動きを保存しました: \(url.lastPathComponent)  (対象 \(clip.targets.count) 個)"))
        } catch {
            log(loc("❌ 動きの保存エラー: \(error.localizedDescription)"))
        }
    }

    /// 動きのファイルを読み込み、今のシーンに付ける (対象は名前 → 番号の順で探す)
    func loadAnimation(from url: URL) {
        guard let loader = sceneLoader else { return }
        do {
            let clip = try AnimationFile.load(url)
            var scene = loader.sceneFile
            let r = clip.apply(to: &scene)
            log(loc("🎞 動きを読み込みました: \(url.lastPathComponent)  (付けた対象 \(r.applied) 個)"))
            if !r.missing.isEmpty { log(loc("   ⚠️ シーンに見つからない対象: ") + r.missing.joined(separator: ", ")) }
            guard r.applied > 0 else { return }
            applyMotion(scene, basePath: loader.basePath, name: loc("動き付き: \(url.lastPathComponent)"))
        } catch {
            log(loc("❌ 動きの読み込みエラー: \(error.localizedDescription)"))
        }
    }

    // MARK: - Cancel
    func cancelRender() {
        haltPlayback()
        engine?.cancel()
        renderTask?.cancel()
        renderTask = nil
        if isRendering { renderState = .idle }
    }

    // MARK: - Save Image
    func saveImage(to url: URL) {
        guard let img = renderedImage else { return }
        savePNG(image: img, to: url)
        log(loc("💾 保存完了: \(url.lastPathComponent)"))
    }

    // MARK: - Animation Playback
    // 再生: 以前は 1/fps ごとにパストレーサの低画質プレビューを描いていたため、
    //   ・フレームごとにノイズの模様が変わる  ・状態が「プレビュー中 ⇄ 待機中」と切り替わり画面の部品が点滅する
    //   ・描き終わる前に次のフレームが来て、画像が途中で入れ替わる
    // ことでチラついていた。→ 再生中は SceneKit (GPU のラスタライズ、ノイズなし) で 1 枚ずつ順番に描き、
    //   状態表示も変えない。止めたら、その時刻をいつものプレビューで描き直す。
    private var playTask: Task<Void, Never>?
    private var playRenderer: SceneKitFrameRenderer?
    private weak var playLoader: SceneLoader?

    func togglePlayback() {
        if isPlaying { stopPlayback(); return }
        guard let loader = sceneLoader, animationDuration > 0, !isRendering else { return }
        isPlaying = true
        if playRenderer == nil || playLoader !== loader {
            playRenderer = SceneKitFrameRenderer(loader: loader, baker: SceneBaker(loader: loader))
            playLoader = loader
        }
        let s = loader.settings
        let scale = min(1, 960 / Double(max(s.width, 1)))           // 再生は最大 960 幅で
        let W = max(1, Int(Double(s.width) * scale)), H = max(1, Int(Double(s.height) * scale))
        playTask = Task { @MainActor [weak self] in
            var last = Date()
            while let self, self.isPlaying, !Task.isCancelled {
                let dt = 1 / max(self.fps, 1)
                if let img = self.playRenderer?.render(time: self.currentTime, width: W, height: H) {
                    self.renderedImage = img
                }
                // 描くのに時間がかかったときは、その分だけ時刻を進める (実時間と同じ速さで再生)
                let elapsed = Date().timeIntervalSince(last)
                last = Date()
                let step = max(dt, min(elapsed, 0.25))
                self.currentTime = (self.currentTime + step).truncatingRemainder(dividingBy: max(0.001, self.animationDuration))
                let wait = dt - Date().timeIntervalSince(last)
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                else { await Task.yield() }
            }
        }
    }

    /// 再生を止めるだけ (描き直さない。レンダリング開始・シーンの読み込み時)
    private func haltPlayback() {
        guard isPlaying else { return }
        isPlaying = false
        playTask?.cancel()
        playTask = nil
    }

    func stopPlayback() {
        guard isPlaying else { return }
        isPlaying = false
        playTask?.cancel()
        playTask = nil
        playTimer?.invalidate()
        playTimer = nil
        Task { await renderPreview() }          // 止めた時刻を、選んでいるレンダラで描き直す
    }

    // MARK: - Computed
    var progressValue: Double {
        switch renderState {
        case .rendering(let p): return p
        case .renderingAnimation(_, _, let p): return p
        default: return 0
        }
    }

    var statusText: String {
        switch renderState {
        case .idle:        return loc("待機中")
        case .loading:     return loc("読み込み中...")
        case .previewing:  return loc("プレビュー生成中...")
        case .rendering(let p): return loc("レンダリング中 \(Int(p*100))%")
        case .renderingAnimation(let f, let t, _): return loc("フレーム \(f) / \(t)")
        case .done:        return loc("完了")
        case .error(let e): return loc("エラー: \(e)")
        }
    }

    var isRendering: Bool {
        switch renderState {
        case .rendering, .renderingAnimation, .previewing, .loading: return true
        default: return false
        }
    }

    private func buildSceneInfo(_ loader: SceneLoader) {
        var lines = [loc("📦 オブジェクト:")]
        for obj in loader.sceneFile.objects { lines.append("  • [\(obj.type)] \(obj.name ?? obj.material)") }
        lines.append(loc("\n💡 光源:"))
        for light in loader.sceneFile.lights {
            lines.append(loc("  • \(light.type)  強度: \(light.intensity)"))
        }
        lines.append(loc("\n🎨 マテリアル:"))
        for (k, m) in loader.sceneFile.materials { lines.append("  • \(k) [\(m.type)]") }
        sceneInfo = lines.joined(separator: "\n")
    }

    func log(_ msg: String) {
        let ts = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        renderLog.append("[\(ts)] \(msg)")
        if renderLog.count > 300 { renderLog.removeFirst(50) }
    }
}
