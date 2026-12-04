import SwiftUI
import AppKit
import UniformTypeIdentifiers

// =====================================================================
// EditorWindow.swift
// ---------------------------------------------------------------------
// シーンエディタの「別ウィンドウ」全体のレイアウトです (Blender / Unity 風)。
//
//   ┌ ツールバー (開く/保存/元に戻す/ツール/表示/追加/レンダリングへ) ─────────┐
//   ├─────────┬───────────────────────────────┬───────────────┤
//   │アウトライナ│  上面(Top)     │ 正面(Front)         │ インスペクタ   │
//   │ (一覧)   │  ───────────────────────────  │ (座標・色・材質)│
//   │         │  側面(Right)   │ 立体(Perspective)   │               │
//   │         ├───────────────────────────────┤               │
//   │         │  タイムライン (アニメーション編集)         │               │
//   └─────────┴───────────────────────────────┴───────────────┘
//
// 全ビューは同じ EditorState (シーン・選択) を共有しているので、
// どこで編集しても、他のビュー・一覧・数値欄が同時に更新されます。
//
// 【学習ポイント】単一の「真実の情報源 (Single Source of Truth)」
//   シーンのデータは EditorState.scene の1か所だけ。各画面はそれを
//   「表示」して「書き換え」を依頼するだけ。画面ごとにデータを持たないので
//   画面間のずれが起きません。これは SwiftUI の基本設計です。
// =====================================================================

struct EditorWindow: View {
    @ObservedObject var state: EditorState
    /// レンダリング側 (メイン画面) の状態。「レンダリングへ送る」で使う。
    @ObservedObject var renderVM: RenderViewModel

    /// 画面の分割方法
    enum Layout: String, CaseIterable {
        case quad = "4分割"
        case perspectiveOnly = "立体のみ"
    }
    @State private var layout: Layout = .quad
    @State private var showTimeline = true
    @State private var message: String?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                OutlinerView(state: state)
                    .frame(minWidth: 170, idealWidth: 200, maxWidth: 280)

                VSplitView {
                    viewGrid
                        .frame(minHeight: 300)
                    if showTimeline {
                        TimelineView(state: state)
                            .frame(minHeight: 120, idealHeight: 170, maxHeight: 320)
                    }
                }

                InspectorView(state: state)
                    .frame(minWidth: 280, idealWidth: 310, maxWidth: 400)
            }
            if let message {
                Divider()
                Text(message).font(.caption).padding(4).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 1100, minHeight: 700)
        .onDisappear { state.stopPlay() }
        // 目に見えないボタンでキーボードショートカットを登録するテクニック
        .background(shortcuts)
    }

    // -----------------------------------------------------------------
    // 3面図 + 立体図
    // -----------------------------------------------------------------
    @ViewBuilder
    private var viewGrid: some View {
        switch layout {
        case .quad:
            VStack(spacing: 2) {
                HStack(spacing: 2) {
                    ViewportView(state: state, kind: .top)
                    ViewportView(state: state, kind: .front)
                }
                HStack(spacing: 2) {
                    ViewportView(state: state, kind: .right)
                    ViewportView(state: state, kind: .perspective)
                }
            }
            .background(Color.black.opacity(0.4))
        case .perspectiveOnly:
            ViewportView(state: state, kind: .perspective)
        }
    }

    // -----------------------------------------------------------------
    // ツールバー
    // -----------------------------------------------------------------
    private var toolbar: some View {
        HStack(spacing: 10) {
            Button { openFile() } label: { Label(loc("開く"), systemImage: "folder") }
            Button { saveFile() } label: { Label(loc("保存"), systemImage: "square.and.arrow.down") }
                .keyboardShortcut("s")
                .help(loc("上書き保存 (確認あり) (⌘S)"))
            Button { saveFileAs() } label: { Label(loc("別名で保存"), systemImage: "square.and.arrow.down.on.square") }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .help(loc("保存先と名前を選んで保存 (⇧⌘S)"))

            Divider().frame(height: 18)

            Button { state.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!state.canUndo).keyboardShortcut("z").help(loc("元に戻す (⌘Z)"))
            Button { state.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!state.canRedo).keyboardShortcut("z", modifiers: [.command, .shift]).help(loc("やり直す (⇧⌘Z)"))

            Divider().frame(height: 18)

            // 操作ツール (G / R / S キーでも切替)
            Picker("", selection: $state.tool) {
                ForEach(ToolMode.allCases, id: \.self) { Label($0.localizedName, systemImage: $0.icon).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 230)

            // ワイヤーフレーム / ソリッド (W キーでも切替)
            Picker("", selection: $state.shadeMode) {
                ForEach(ShadeMode.allCases, id: \.self) { Text($0.localizedName).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 190)

            Toggle(loc("スナップ"), isOn: $state.snapEnabled).toggleStyle(.checkbox)
                .help(loc("移動をグリッド単位にそろえる / 回転は15度刻み"))
            if state.snapEnabled {
                TextField("", value: $state.snapStep, format: .number)
                    .frame(width: 44).textFieldStyle(.roundedBorder)
            }

            Divider().frame(height: 18)

            addMenu
            animMenu

            Spacer()

            Picker("", selection: $layout) {
                ForEach(Layout.allCases, id: \.self) { Text($0.localizedName).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 140)
            Toggle(loc("タイムライン"), isOn: $showTimeline).toggleStyle(.checkbox)

            Button { sendToRenderer() } label: { Label(loc("レンダリングへ"), systemImage: "camera.filters") }
                .help(loc("編集中のシーンをメイン画面へ送ってプレビュー・レンダリングする"))
        }
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var addMenu: some View {
        Menu {
            Section(loc("オブジェクト")) {
                ForEach(EditorCatalog.objects, id: \.0) { type, name in
                    Button(name) { state.addObject(type: type) }
                }
            }
            Section(loc("光源")) {
                ForEach(EditorCatalog.lights, id: \.0) { type, name in
                    Button(name) { state.addLight(type: type) }
                }
            }
            Section(loc("ファイル")) {
                Button(loc("3Dモデル (glTF / GLB / OBJ / STL)…")) { addModelFile() }
            }
        } label: {
            Label(loc("追加"), systemImage: "plus.circle")
        }
        .menuStyle(.borderlessButton).fixedSize()
    }

    /// 動き (アニメーション) のファイル: JSON 式 / glTF 式の読み書きと、動き付き glTF の書き出し
    private var animMenu: some View {
        Menu {
            Button(loc("動きを読み込む… (.anim.json / .glb / .gltf)")) { importAnimation() }
            Button(loc("動きを保存… (JSON 式 / glTF 式)")) { exportAnimation() }
                .disabled(AnimClip.from(scene: state.scene).isEmpty)
            Divider()
            Button(loc("シーンを動き付き glTF (.glb) に書き出す…")) { exportSceneGLTF() }
            Divider()
            Menu(loc("カメラワークを自動生成")) {
                ForEach(CameraWork.allCases.filter { !$0.needsNoFloor }) { w in
                    Button { generateCameraWork(w) } label: { Label(w.localizedName, systemImage: w.icon) }
                }
                Section(loc("床なし・全方向 (真上・真下も通る)")) {
                    ForEach(CameraWork.allCases.filter { $0.needsNoFloor }) { w in
                        Button { generateCameraWork(w) } label: {
                            Label(w.localizedName + (CameraWork.floorHeight(state.scene) != nil ? loc("  ※床を隠します") : ""),
                                  systemImage: w.icon)
                        }
                    }
                }
            }
            Divider()
            Button(loc("宇宙戦闘シーンを生成… (要塞星・母艦・戦闘機)")) { generateSpaceBattle() }
            Divider()
            Button(loc("動きをすべて消す")) { clearAnimation() }
        } label: {
            Label(loc("動き"), systemImage: "film")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help(loc("動きだけを別ファイルで保存・読み込み (JSON / glTF 両対応)。同じ名前の物体に付け替えられます"))
    }

    private func importAnimation() {
        let panel = NSOpenPanel()
        panel.title = loc("動きのファイルを開く")
        panel.allowedContentTypes = AnimationFileTypes.all
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let clip = try AnimationFile.load(url)
            var sc = state.scene
            let r = clip.apply(to: &sc)
            guard r.applied > 0 else {
                message = loc("付けられる対象がありません (見つからない名前: \(r.missing.joined(separator: ", ")))")
                return
            }
            state.recordUndo()
            state.scene = sc
            state.currentTime = 0
            message = loc("動きを読み込みました: \(url.lastPathComponent) — \(r.applied) 個に付けました")
                + (r.missing.isEmpty ? "" : loc(" / 見つからない対象: \(r.missing.joined(separator: ", "))"))
        } catch {
            message = loc("動きの読み込みエラー: \(error.localizedDescription)")
        }
    }

    private func exportAnimation() {
        var clip = AnimClip.from(scene: state.scene)
        guard !clip.isEmpty else { message = loc("保存する動きがありません"); return }
        let base = state.fileURL?.deletingPathExtension().lastPathComponent ?? "motion"
        guard let url = AnimationFileTypes.askSaveURL(defaultName: base) else { return }
        clip.name = base
        do {
            try AnimationFile.save(clip, to: url)
            message = loc("動きを保存しました: \(url.lastPathComponent) (対象 \(clip.targets.count) 個)")
        } catch {
            message = loc("動きの保存エラー: \(error.localizedDescription)")
        }
    }

    private func exportSceneGLTF() {
        let panel = NSSavePanel()
        panel.title = loc("動き付き glTF を書き出す")
        panel.nameFieldStringValue = (state.fileURL?.deletingPathExtension().lastPathComponent ?? "scene") + ".glb"
        panel.allowedContentTypes = ["glb", "gltf"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let scene = state.scene
        let base = state.fileURL?.deletingLastPathComponent().path ?? NSHomeDirectory()
        message = loc("書き出し中… (大きなモデルは数秒かかります)")
        Task { @MainActor in
            do {
                let report = try await Task.detached(priority: .userInitiated) {
                    try SceneExporter.export(loader: SceneLoader(scene: scene, basePath: base), to: url)
                }.value
                message = loc("書き出しました: \(url.lastPathComponent) — 物体 \(report.objects) 個 / 動く対象 \(report.animatedTargets) 個")
                    + (report.notes.isEmpty ? "" : " (\(report.notes.joined(separator: " / ")))")
            } catch {
                message = loc("書き出しエラー: \(error.localizedDescription)")
            }
        }
    }

    /// 今のカメラ位置・注視点をもとに動きを作る (長さは今のアニメーションの長さ。無ければ 6 秒)
    private func generateCameraWork(_ w: CameraWork) {
        state.stopPlay()
        state.recordUndo()
        let dur = state.scene.animation?.duration ?? 6
        var hidden = 0
        if w.needsNoFloor { hidden = CameraWork.hideFloors(&state.scene) }    // 下からも見るので床は隠す
        let msg = CameraWork.apply(w, to: &state.scene, duration: dur, fps: state.scene.animation?.fps ?? 24)
        state.currentTime = 0
        message = loc("動きを自動生成しました: \(msg)") + (hidden > 0 ? loc(" / 床 \(hidden) 枚を非表示に") : "")
            + loc("  — タイムラインで細かく直せます (⌘Z で戻せます)")
    }

    /// 宇宙戦闘シーンを作ってエディタで開く (今のシーンは置き換え)
    private func generateSpaceBattle() {
        if state.isDirty {
            switch SaveConfirm.askUnsaved(name: state.fileURL?.lastPathComponent ?? loc("編集中のシーン")) {
            case .save: saveFile(confirmOverwrite: false); if state.isDirty { return }
            case .discard: break
            case .cancel: return
            }
        }
        let panel = NSOpenPanel()
        panel.title = loc("宇宙戦闘シーンを作るフォルダを選択")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = loc("ここに作成")
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        do {
            let url = try SpaceBattle.generate(into: dir)
            try state.load(from: url)
            message = loc("宇宙戦闘シーンを作りました: \(url.path) — 船は glTF なのでエディタでは大きさの箱で表示されます。「レンダリングへ」で確認できます")
        } catch {
            message = loc("生成エラー: \(error.localizedDescription)")
        }
    }

    private func clearAnimation() {
        state.recordUndo()
        for i in state.scene.objects.indices { state.scene.objects[i].animation = nil }
        for i in state.scene.lights.indices { state.scene.lights[i].animation = nil }
        state.scene.camera.animation = nil
        message = loc("動きをすべて消しました (⌘Z で戻せます)")
    }

    /// ショートカットだけを持つ見えないボタン群
    private var shortcuts: some View {
        Group {
            // I (キー挿入) と スペース (再生) は 3D ビューのキー操作で受ける。
            // 修飾キーなしのショートカットにすると、名前や数値の入力欄で I・スペースが打てなくなるため。
            EmptyView()
        }
        .opacity(0).frame(width: 0, height: 0)
    }

    // -----------------------------------------------------------------
    // ファイル操作
    // -----------------------------------------------------------------
    private func openFile() {
        // 編集中の変更があれば、先に保存するか確認する
        if state.isDirty {
            switch SaveConfirm.askUnsaved(name: state.fileURL?.lastPathComponent ?? loc("編集中のシーン")) {
            case .save: saveFile(confirmOverwrite: false); if state.isDirty { return }
            case .discard: break
            case .cancel: return
            }
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try state.load(from: url)
            message = loc("読み込みました: \(url.lastPathComponent)")
        } catch {
            message = loc("読み込みエラー: \(error.localizedDescription)")
        }
    }

    /// 保存。既存のファイルに上書きするときは確認する (上書き / 別名で保存 / キャンセル)
    private func saveFile(confirmOverwrite: Bool = true) {
        guard let cur = state.fileURL else { saveFileAs(); return }
        if confirmOverwrite {
            switch SaveConfirm.askOverwrite(name: cur.lastPathComponent) {
            case .overwrite: break
            case .saveAs: saveFileAs(); return
            case .cancel: return
            }
        }
        write(to: cur)
    }

    /// 別名で保存 (保存先を選ぶ)
    private func saveFileAs() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = state.fileURL?.lastPathComponent ?? ((state.suggestedName ?? "scene") + ".json")
        if let dir = state.fileURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        guard panel.runModal() == .OK, let url = panel.url else { return }   // 既存ファイルを選ぶと macOS が上書き確認を出す
        write(to: url)
    }

    private func write(to url: URL) {
        do {
            try state.save(to: url)
            // メイン画面で同じファイルを開いているなら、リロードで反映できることを伝える
            if renderVM.currentSceneURL?.standardizedFileURL == url.standardizedFileURL {
                message = loc("保存しました: \(url.lastPathComponent)  — メイン画面の「リロード」(⌘R) で反映できます")
            } else {
                message = loc("保存しました: \(url.lastPathComponent)")
            }
        } catch {
            message = loc("保存エラー: \(error.localizedDescription)")
        }
    }

    /// 3D モデルファイルを選んでシーンに追加する
    private func addModelFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["gltf", "glb", "obj", "stl"].compactMap { UTType(filenameExtension: $0) }
        panel.message = loc("追加する 3D モデルを選んでください (glTF は .bin や textures フォルダも同じ場所に必要です)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.addModel(url: url)
        message = loc("モデルを追加しました: \(url.lastPathComponent)  (エディタでは大きさの箱で表示されます)")
    }

    /// 編集中のシーンをメイン画面のレンダラへ渡す
    private func sendToRenderer() {
        state.stopPlay()
        let base = state.fileURL?.deletingLastPathComponent().path ?? NSHomeDirectory()
        renderVM.loadScene(state.scene, basePath: base, name: state.fileURL?.lastPathComponent ?? loc("(編集中のシーン)"))
        message = loc("メイン画面へ送りました。メイン画面でプレビュー/レンダリングできます。")
    }
}


// MARK: - 保存の確認ダイアログ (シーンエディタ・glTF エディタ共通)
enum SaveConfirm {
    enum OverwriteChoice { case overwrite, saveAs, cancel }
    enum UnsavedChoice { case save, discard, cancel }

    /// 「上書き保存しますか？」 — 上書き / 別名で保存 / キャンセル
    @MainActor
    static func askOverwrite(name: String) -> OverwriteChoice {
        let a = NSAlert()
        a.messageText = loc("「\(name)」に上書き保存しますか？")
        a.informativeText = loc("元のファイルの内容は置き換えられ、元に戻せません。")
        a.alertStyle = .warning
        a.addButton(withTitle: loc("上書き保存"))
        a.addButton(withTitle: loc("別名で保存…"))
        a.addButton(withTitle: loc("キャンセル"))
        switch a.runModal() {
        case .alertFirstButtonReturn: return .overwrite
        case .alertSecondButtonReturn: return .saveAs
        default: return .cancel
        }
    }

    /// 「保存していない変更があります」 — 保存 / 保存しない / キャンセル
    @MainActor
    static func askUnsaved(name: String) -> UnsavedChoice {
        let a = NSAlert()
        a.messageText = loc("「\(name)」の変更を保存しますか？")
        a.informativeText = loc("保存しないと、編集した内容は失われます。")
        a.addButton(withTitle: loc("保存"))
        a.addButton(withTitle: loc("保存しない"))
        a.addButton(withTitle: loc("キャンセル"))
        switch a.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
    }
}


// MARK: - 動きのファイルの種類 (メイン画面・シーンエディタ・glTF エディタ共通)
enum AnimationFileTypes {
    static var all: [UTType] { ["json", "glb", "gltf"].compactMap { UTType(filenameExtension: $0) } }

    /// 保存先と形式を選ぶ。形式は「JSON 式 (.anim.json)」か「glTF 式 (.glb)」
    @MainActor
    static func askSaveURL(defaultName: String) -> URL? {
        let a = NSAlert()
        a.messageText = loc("動きを保存する形式を選んでください")
        a.informativeText = loc("JSON 式: このアプリのシーンに付け替えやすい形式 (.anim.json)\nglTF 式: 他のソフトでも使える標準形式 (.glb)。動きの対象は名前つきの空のノードとして入ります")
        a.addButton(withTitle: loc("JSON 式 (.anim.json)"))
        a.addButton(withTitle: loc("glTF 式 (.glb)"))
        a.addButton(withTitle: loc("キャンセル"))
        let ext: String
        switch a.runModal() {
        case .alertFirstButtonReturn: ext = "anim.json"
        case .alertSecondButtonReturn: ext = "glb"
        default: return nil
        }
        let panel = NSSavePanel()
        panel.title = loc("動きを保存")
        panel.nameFieldStringValue = "\(defaultName).\(ext)"
        panel.allowedContentTypes = ext == "glb" ? [UTType(filenameExtension: "glb")].compactMap { $0 } : [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url
    }
}
