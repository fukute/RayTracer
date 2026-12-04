import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Content View
struct ContentView: View {
    /// レンダリング側の状態。エディタ画面からも使うので App が持ち、ここでは受け取るだけ。
    @ObservedObject var vm: RenderViewModel
    /// シーンエディタの状態 (「シーンエディタで編集」で、ここのシーンを渡す)
    @EnvironmentObject var editor: EditorState
    @Environment(\.openWindow) private var openWindow
    @State private var showFilePicker = false
    @State private var showSavePicker = false
    @State private var showAnimExport = false
    @State private var sidebarTab: SidebarTab = .controls

    enum SidebarTab: String, CaseIterable {
        case controls = "コントロール"
        case log      = "ログ"
        case info     = "シーン情報"
        var icon: String {
            switch self {
            case .controls: return "slider.horizontal.3"
            case .log:      return "terminal"
            case .info:     return "info.circle"
            }
        }
    }

    /// 開けるファイル: シーン JSON と 3D モデル (glTF / GLB / OBJ / STL)
    static var openableTypes: [UTType] {
        [.json] + ["gltf", "glb", "obj", "stl"].compactMap { UTType(filenameExtension: $0) }
    }

    var body: some View {
        NavigationSplitView {
            sidebarView
                .navigationSplitViewColumnWidth(min: 290, ideal: 320, max: 380)
        } detail: {
            renderCanvasView
        }
        .toolbar { toolbarItems }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: Self.openableTypes) { result in
            if case .success(let url) = result { vm.loadScene(from: url) }
        }
        .fileExporter(isPresented: $showSavePicker,
                      document: ImageDocument(image: vm.renderedImage),
                      contentType: .png, defaultFilename: "render.png") { result in
            if case .success(let url) = result { vm.saveImage(to: url) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openScene)) { _ in
            showFilePicker = true
        }
    }

    // MARK: - Sidebar
    var sidebarView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(SidebarTab.allCases, id: \.self) { tab in
                    Button { sidebarTab = tab } label: {
                        VStack(spacing: 3) {
                            Image(systemName: tab.icon).font(.system(size: 13))
                            Text(tab.localizedName).font(.caption2)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(sidebarTab == tab
                            ? Color.accentColor.opacity(0.18)
                            : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(Color(NSColor.windowBackgroundColor))
            Divider()

            Group {
                switch sidebarTab {
                case .controls: controlsPanel
                case .log:      logPanel
                case .info:     infoPanel
                }
            }
        }
    }

    // MARK: - Controls Panel
    var controlsPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {

                // Status
                statusCard

                // Open / Sample
                GroupBox {
                    VStack(spacing: 8) {
                        Button { showFilePicker = true } label: {
                            Label(loc("JSON シーンを開く"), systemImage: "folder.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        Button { createSampleScene() } label: {
                            Label(loc("サンプルシーン作成"), systemImage: "sparkles")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button { createSpaceBattle() } label: {
                            Label(loc("宇宙戦闘シーンを生成"), systemImage: "airplane.departure")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .help(loc("要塞星を守る守備艦隊と、攻めてくる攻撃艦隊の戦闘アニメ (12 秒・カット割り付き) を、船のモデルごと作ります"))
                    }
                } label: { Label(loc("シーン"), systemImage: "doc.badge.plus").font(.caption.bold()) }

                if vm.sceneLoaded {
                    rendererControls
                    renderControls
                    if vm.animationDuration > 0 { animationControls } else { quickAnimationControls }
                    if vm.renderedImage != nil { outputControls }
                }

                Spacer(minLength: 0)
            }
            .padding(12)
        }
    }

    // MARK: - Status Card
    var statusCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                    Text(vm.statusText).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if vm.isRendering {
                        ProgressView().scaleEffect(0.55)
                    }
                }
                if vm.isRendering {
                    ProgressView(value: vm.progressValue)
                        .animation(.linear(duration: 0.3), value: vm.progressValue)
                    Text("\(Int(vm.progressValue * 100))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if vm.renderStats.totalTime > 0 {
                    Text(loc("最終レンダリング時間: \(String(format: "%.1f", vm.renderStats.totalTime))秒"))
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
        } label: { Label(loc("ステータス"), systemImage: "waveform").font(.caption.bold()) }
    }

    // MARK: - レンダラの選択 (CPU / GPU Metal / GPU 高速プレビュー)
    var rendererControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Picker("", selection: $vm.renderBackend) {
                    ForEach(RenderBackend.allCases) { b in Text(b.localizedName).tag(b) }
                }
                .labelsHidden()
                Text(vm.renderBackend.note).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if vm.renderBackend != .sceneKit {
                    Toggle(loc("ノイズ除去 (少ないサンプルでもきれいに)"), isOn: $vm.denoise).font(.caption)
                    Toggle(loc("適応サンプリング (落ち着いた画素は早めに終了)"), isOn: $vm.adaptive).font(.caption)
                    if vm.denoise {
                        Text(loc("ノイズ除去を使うなら、サンプル数 (samplesPerPixel) は 16〜32 程度で十分なことが多いです"))
                            .font(.caption2).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .disabled(vm.isRendering)
        } label: {
            Label(loc("レンダラ"), systemImage: "cpu").font(.caption.bold())
        }
    }

    // MARK: - Render Controls
    var renderControls: some View {
        GroupBox {
            VStack(spacing: 8) {
                // Quality buttons
                HStack(spacing: 6) {
                    qualityButton(label: loc("プレビュー"), icon: "eye", color: .blue) {
                        Task { await vm.renderPreview() }
                    }
                    qualityButton(label: loc("ミディアム"), icon: "photo", color: .indigo) {
                        vm.renderMedium()
                    }
                    qualityButton(label: loc("フル品質"), icon: "sparkle", color: .orange) {
                        vm.startRender()
                    }
                }
                .disabled(vm.isRendering)

                Button {
                    vm.cancelRender()
                } label: {
                    Label(loc("レンダリング停止"), systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(!vm.isRendering)
            }
        } label: { Label(loc("レンダリング"), systemImage: "photo.artframe").font(.caption.bold()) }
    }

    func qualityButton(label: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 16))
                Text(label).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .buttonStyle(.bordered)
        .tint(color)
    }

    // MARK: - アニメーションが無いシーン用: ワンクリックで動きを付ける
    @State private var quickDuration: Double = 6

    var quickAnimationControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(loc("このシーンにはアニメーションがありません。動きを付けると MP4 などに書き出せます。"))
                    .font(.caption).foregroundStyle(.secondary)
                Stepper(value: $quickDuration, in: 1...60, step: 1) {
                    Text(loc("長さ \(Int(quickDuration)) 秒")).font(.caption)
                }
                Button { vm.addCameraWork(.orbit, duration: quickDuration) } label: {
                    Label(loc("カメラが周りを一周"), systemImage: "camera.rotate").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button { vm.addCameraWork(.spin, duration: quickDuration) } label: {
                    Label(loc("物体がその場で回転"), systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                cameraWorkMenu(duration: quickDuration)
                Text(loc("細かな動きはシーンエディタ (⇧⌘E) / glTF エディタ (⇧⌘G) のタイムラインで作れます")).font(.caption2).foregroundStyle(.tertiary)
                animationFileButtons
            }
            .disabled(vm.isRendering)
        } label: {
            Label(loc("アニメーション"), systemImage: "film").font(.caption.bold())
        }
    }

    // MARK: - シーンエディタへ渡す
    /// 今のシーン (自動生成した動きを含む) をシーンエディタに読み込んで、エディタを開く
    func openInSceneEditor() {
        guard let picked = vm.sceneForEditor() else { return }
        let scene = picked.scene, name = picked.name
        if editor.isDirty {
            let a = NSAlert()
            a.messageText = loc("シーンエディタで編集中のシーンを置き換えますか？")
            a.informativeText = loc("「\(editor.fileURL?.lastPathComponent ?? loc("編集中のシーン"))」の保存していない変更は失われます。")
            a.alertStyle = .warning
            a.addButton(withTitle: loc("置き換える"))
            a.addButton(withTitle: loc("キャンセル"))
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        editor.load(scene: scene, name: name)
        openWindow(id: "editor")
        vm.log(loc("✏️ シーンエディタに読み込みました: \(name) — タイムラインでカメラのキーを直せます。直したら「レンダリングへ」で戻せます"))
    }

    // MARK: - カメラワークの自動生成メニュー
    @State private var cameraWorkSpin = true

    /// 一周・回転を組み合わせたダイナミックなカメラアングルを自動で作る
    func cameraWorkMenu(duration: Double) -> some View {
        Menu {
            Section(loc("組み合わせ (カメラ + 物体の回転)")) {
                ForEach([CameraWork.orbitSpin, .dynamic]) { w in
                    Button { vm.addCameraWork(w, duration: duration) } label: { Label(w.localizedName, systemImage: w.icon) }
                }
            }
            Section(loc("カメラワーク")) {
                ForEach([CameraWork.orbit, .spiral, .flyby, .random]) { w in
                    Button { vm.addCameraWork(w, duration: duration, spin: cameraWorkSpin) } label: {
                        Label(w.localizedName, systemImage: w.icon)
                    }
                }
                Toggle(loc("物体も回転させる"), isOn: $cameraWorkSpin)
            }
            Section(loc("床なし・全方向 (真上・真下も通る)")) {
                ForEach([CameraWork.sphere, .tumble]) { w in
                    Button { vm.addCameraWork(w, duration: duration) } label: {
                        Label(w.localizedName + (vm.sceneHasFloor ? loc("  ※床を隠します") : ""), systemImage: w.icon)
                    }
                }
            }
            Section(loc("物体")) {
                Button { vm.addCameraWork(.spin, duration: duration) } label: {
                    Label(CameraWork.spin.localizedName, systemImage: CameraWork.spin.icon)
                }
            }
            if vm.overlay != nil || vm.overlayHidesFloor {
                Divider()
                Button(loc("メイン画面で付けた動きを外す")) { vm.clearOverlay() }
            }
        } label: {
            Label(loc("ダイナミックなカメラワークを自動生成"), systemImage: "sparkles").frame(maxWidth: .infinity)
        }
        .menuStyle(.borderlessButton)
        .padding(.vertical, 3)
        .help(loc("今のカメラ位置と注視点をもとに、一周・上下・寄り引き・らせん・フライバイなどの動きを作ります"))
    }

    // MARK: - Animation Controls
    var animationControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                // Timeline
                HStack(spacing: 8) {
                    Text(loc("時刻")).font(.caption).foregroundStyle(.secondary).frame(width: 28)
                    Slider(value: $vm.currentTime, in: 0...max(0.001, vm.animationDuration))
                        .onChange(of: vm.currentTime) { newVal in
                            // Debounced preview on drag end handled by .onEditingChanged
                        }
                    Text(String(format: "%.2fs", vm.currentTime))
                        .font(.caption.monospacedDigit()).frame(width: 48)
                }

                // Playback
                HStack {
                    Button { vm.currentTime = 0; Task { await vm.renderPreview() } } label: {
                        Image(systemName: "backward.end.fill")
                    }.buttonStyle(.bordered)

                    Button { vm.togglePlayback() } label: {
                        Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                            .frame(width: 24)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(vm.isPlaying ? .orange : .accentColor)

                    Button { vm.currentTime = vm.animationDuration; Task { await vm.renderPreview() } } label: {
                        Image(systemName: "forward.end.fill")
                    }.buttonStyle(.bordered)

                    Spacer()

                    VStack(alignment: .trailing, spacing: 1) {
                        Text("\(Int(vm.fps))fps").font(.caption2).foregroundStyle(.secondary)
                        Text(loc("\(Int(vm.animationDuration * vm.fps))フレーム")).font(.caption2).foregroundStyle(.tertiary)
                    }
                }

                Divider()

                // Export format picker
                Picker(loc("出力形式"), selection: $vm.exportFormat) {
                    ForEach(ExportFormat.allCases, id: \.self) { fmt in
                        Label(fmt.localizedName, systemImage: fmt.icon).tag(fmt)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()

                ForEach(ExportFormat.allCases, id: \.self) { fmt in
                    if vm.exportFormat == fmt {
                        Text(exportFormatDescription(fmt))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }

                Button { showAnimExport = true } label: {
                    Label(loc("アニメーション書き出し"), systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(vm.isRendering)

                Divider()
                cameraWorkMenu(duration: vm.animationDuration)
                Button { openInSceneEditor() } label: {
                    Label(loc("シーンエディタで動きを編集"), systemImage: "slider.horizontal.below.square.and.square.filled")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(vm.isRendering)
                .help(loc("自動生成したカメラワークなど、今の動きをシーンエディタのタイムラインに読み込みます"))
                animationFileButtons
            }
        } label: {
            Label(loc("アニメーション (\(String(format: "%.1f", vm.animationDuration))s)"),
                  systemImage: "film").font(.caption.bold())
        }
        .sheet(isPresented: $showAnimExport) {
            AnimationExportSheet(vm: vm)
        }
    }

    func exportFormatDescription(_ fmt: ExportFormat) -> String {
        switch fmt {
        case .mp4:         return loc("H.264/MP4 動画ファイルに書き出します")
        case .pngSequence: return loc("連番 PNG (frame_0000.png ...) に書き出します")
        case .gif:         return loc("PNG 書き出し後 ffmpeg で GIF 変換可能")
        case .gltf:        return loc("形・材質・光源・カメラと動きを glTF に書き出します (絵は描かないのですぐ終わります)。glTF エディタや Blender で開けます")
        }
    }

    // MARK: - 動き (アニメーション) だけのファイル
    var animationFileButtons: some View {
        HStack(spacing: 6) {
            Button { openAnimationFile() } label: {
                Label(loc("動きを読み込む…"), systemImage: "square.and.arrow.down.on.square").frame(maxWidth: .infinity)
            }
            .help(loc("動きのファイル (.json / .glb / .gltf) を今のシーンに付けます。対象は名前で探します"))
            Button { saveAnimationFile() } label: {
                Label(loc("動きを保存…"), systemImage: "square.and.arrow.up.on.square").frame(maxWidth: .infinity)
            }
            .help(loc("今のシーンの動きだけを保存します (.json = JSON 式 / .glb・.gltf = glTF 式)"))
            .disabled(vm.animationDuration <= 0)
        }
        .buttonStyle(.bordered).controlSize(.small)
        .disabled(vm.isRendering || !vm.sceneLoaded)
    }

    func openAnimationFile() {
        let panel = NSOpenPanel()
        panel.title = loc("動きのファイルを開く")
        panel.allowedContentTypes = AnimationFileTypes.all
        guard panel.runModal() == .OK, let url = panel.url else { return }
        vm.loadAnimation(from: url)
    }

    func saveAnimationFile() {
        guard let url = AnimationFileTypes.askSaveURL(defaultName: "motion") else { return }
        vm.saveAnimation(to: url)
    }

    // MARK: - Output Controls
    var outputControls: some View {
        GroupBox {
            Button { showSavePicker = true } label: {
                Label(loc("PNG として保存"), systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        } label: { Label(loc("保存"), systemImage: "square.and.arrow.up").font(.caption.bold()) }
    }

    // MARK: - Log Panel
    var logPanel: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(vm.renderLog.enumerated()), id: \.offset) { idx, msg in
                        Text(msg)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(logColor(for: msg))
                            .textSelection(.enabled)
                            .id(idx)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: vm.renderLog.count) { _ in
                withAnimation { proxy.scrollTo(vm.renderLog.count - 1) }
            }
        }
    }

    func logColor(for msg: String) -> Color {
        if msg.contains("❌") { return .red }
        if msg.contains("✅") { return .green }
        if msg.contains("🎨") || msg.contains("🎬") { return .orange }
        return .secondary
    }

    // MARK: - Info Panel
    var infoPanel: some View {
        ScrollView {
            Text(vm.sceneInfo.isEmpty ? loc("シーンが読み込まれていません") : vm.sceneInfo)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
    }

    // MARK: - Render Canvas
    var renderCanvasView: some View {
        ZStack {
            Color(NSColor.underPageBackgroundColor)
                .ignoresSafeArea()

            if let img = vm.renderedImage {
                GeometryReader { geo in
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .shadow(color: .black.opacity(0.4), radius: 24, x: 0, y: 8)
                }
                .padding(24)
            } else {
                emptyStateView
            }

            // Overlay progress bar at bottom
            if vm.isRendering && vm.progressValue > 0 {
                VStack {
                    Spacer()
                    VStack(spacing: 4) {
                        ProgressView(value: vm.progressValue)
                            .progressViewStyle(.linear)
                        Text(vm.statusText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                }
            }
        }
    }

    var emptyStateView: some View {
        VStack(spacing: 20) {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .frame(width: 120, height: 120)
                Image(systemName: "camera.filters")
                    .font(.system(size: 52))
                    .foregroundStyle(.tertiary)
            }
            VStack(spacing: 8) {
                Text("Ray Tracer")
                    .font(.title2.bold())
                    .foregroundStyle(.primary)
                Text(loc("JSON シーンファイルを開いてレンダリングを開始"))
                    .foregroundStyle(.secondary)
                Text(loc("「シーンを開く」または「サンプルシーン作成」で始める"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Button(loc("サンプルシーン作成")) { createSampleScene() }
                .buttonStyle(.borderedProminent)
        }
    }

    // MARK: - Toolbar
    @ToolbarContentBuilder
    var toolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { showFilePicker = true } label: {
                Image(systemName: "folder")
            }.help(loc("シーンを開く (⌘O)"))

            Button { vm.reloadScene() } label: {
                Image(systemName: "arrow.clockwise")
            }
            .keyboardShortcut("r")
            .disabled(!vm.canReload || vm.isRendering)
            .help(vm.currentSceneURL.map { loc("「\($0.lastPathComponent)」を読み込み直す (⌘R)") } ?? loc("シーンを読み込み直す (⌘R)"))

            Button { openWindow(id: "editor") } label: {
                Image(systemName: "cube.transparent")
            }.help(loc("シーンエディタを開く (⇧⌘E)"))

            Button { openWindow(id: "gltf-editor") } label: {
                Image(systemName: "shippingbox")
            }.help(loc("glTF エディタを開く (⇧⌘G)"))
        }

        ToolbarItemGroup(placement: .principal) {
            HStack(spacing: 6) {
                Image(systemName: "camera.filters")
                    .foregroundStyle(.orange)
                Text("Ray Tracer").font(.headline)
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            LanguageMenu()
            if vm.sceneLoaded {
                Button { Task { await vm.renderPreview() } } label: {
                    Image(systemName: "eye")
                }
                .disabled(vm.isRendering)
                .help(loc("クイックプレビュー"))

                Button { vm.startRender() } label: {
                    Image(systemName: "play.fill")
                }
                .disabled(vm.isRendering)
                .help(loc("フル品質レンダリング"))

                if vm.renderedImage != nil {
                    Button { showSavePicker = true } label: {
                        Image(systemName: "square.and.arrow.down")
                    }.help(loc("画像を保存"))
                }
            }
        }
    }

    var statusColor: Color {
        switch vm.renderState {
        case .idle:                    return .gray
        case .loading, .previewing:    return .yellow
        case .rendering, .renderingAnimation: return .orange
        case .done:                    return .green
        case .error:                   return .red
        }
    }

    // MARK: - 宇宙戦闘シーンの生成
    /// 保存先フォルダを選び、船のモデル (GLB) とシーン JSON を作って開く
    func createSpaceBattle() {
        let panel = NSOpenPanel()
        panel.title = loc("宇宙戦闘シーンを作るフォルダを選択")
        panel.message = loc("このフォルダに space_battle.json と ships フォルダ (船のモデル) を作ります")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = loc("ここに作成")
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        vm.generateSpaceBattle(in: dir)
    }

    // MARK: - Create Sample Scene
    func createSampleScene() {
        let panel = NSSavePanel()
        panel.title = loc("サンプルシーンを保存")
        panel.nameFieldStringValue = "sample_scene.json"
        panel.allowedContentTypes = [.json]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let sample = SampleSceneGenerator.generate()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(sample) {
                try? data.write(to: url)
                vm.loadScene(from: url)
            }
        }
    }
}

// MARK: - Animation Export Sheet
struct AnimationExportSheet: View {
    @ObservedObject var vm: RenderViewModel
    @Environment(\.dismiss) var dismiss
    @State private var exportURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Image(systemName: "film.stack").font(.title2).foregroundStyle(.orange)
                Text(loc("アニメーション書き出し")).font(.headline)
            }

            // Format selection
            GroupBox(loc("出力形式")) {
                Picker("", selection: $vm.exportFormat) {
                    ForEach(ExportFormat.allCases, id: \.self) { fmt in
                        Label(fmt.localizedName, systemImage: fmt.icon).tag(fmt)
                    }
                }
                .pickerStyle(.radioGroup)
                .padding(4)

                if vm.exportFormat == .gltf {
                    HStack {
                        Image(systemName: "info.circle").foregroundStyle(.blue)
                        Text(loc("絵は描かずに、形と動きのデータを書き出します (.glb = 1 ファイル / .gltf = JSON + .bin)"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if vm.exportFormat == .mp4 {
                    HStack {
                        Image(systemName: "info.circle").foregroundStyle(.blue)
                        Text(loc("H.264 エンコード, \(Int(vm.fps))fps, \(Int(vm.animationDuration * vm.fps))フレーム"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // Info
            GroupBox(loc("情報")) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        Text(loc("長さ:")).font(.caption).foregroundStyle(.secondary)
                        Text(String(format: loc("%.1f 秒"), vm.animationDuration)).font(.caption)
                    }
                    GridRow {
                        Text(loc("フレーム数:")).font(.caption).foregroundStyle(.secondary)
                        Text(loc("\(Int(vm.animationDuration * vm.fps)) フレーム")).font(.caption)
                    }
                    GridRow {
                        Text(loc("フレームレート:")).font(.caption).foregroundStyle(.secondary)
                        Text("\(Int(vm.fps)) fps").font(.caption)
                    }
                }
                .padding(4)
            }

            Divider()

            HStack {
                Button(loc("キャンセル")) { dismiss() }
                    .keyboardShortcut(.escape)
                Spacer()
                Button(loc("出力先を選択して書き出し...")) {
                    pickOutputAndExport()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 380)
    }

    func pickOutputAndExport() {
        switch vm.exportFormat {
        case .mp4:
            let panel = NSSavePanel()
            panel.title = loc("MP4 動画を保存")
            panel.nameFieldStringValue = "animation.mp4"
            panel.allowedContentTypes = [UTType(filenameExtension: "mp4") ?? .movie]
            panel.begin { response in
                if response == .OK, let url = panel.url {
                    dismiss()
                    vm.startAnimationRender(outputURL: url, format: .mp4)
                }
            }
        case .gltf:
            let panel = NSSavePanel()
            panel.title = loc("動き付き glTF を保存")
            panel.nameFieldStringValue = "scene.glb"
            panel.allowedContentTypes = ["glb", "gltf"].compactMap { UTType(filenameExtension: $0) }
            panel.begin { response in
                if response == .OK, let url = panel.url {
                    dismiss()
                    vm.startAnimationRender(outputURL: url, format: .gltf)
                }
            }
        case .pngSequence, .gif:
            let panel = NSOpenPanel()
            panel.title = loc("フレームを保存するフォルダを選択")
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.begin { response in
                if response == .OK, let url = panel.url {
                    dismiss()
                    vm.startAnimationRender(outputURL: url, format: vm.exportFormat)
                }
            }
        }
    }
}

// MARK: - Image Document
final class ImageDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.png] }
    var image: NSImage?

    init(image: NSImage?) { self.image = image }
    required init(configuration: ReadConfiguration) throws {}

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard let img = image,
              let tiff = img.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        return FileWrapper(regularFileWithContents: png)
    }
}
