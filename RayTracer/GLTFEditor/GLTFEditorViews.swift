import SwiftUI
import AppKit
import UniformTypeIdentifiers
import simd

// =====================================================================
// GLTFEditorViews.swift  — glTF エディタの画面 (シーンエディタと同じ配置)
// ---------------------------------------------------------------------
//   ┌ ツールバー (開く/保存/元に戻す/ツール/表示/レンダリングへ) ───────────┐
//   ├────────────┬──────────────────────────┬───────────────┤
//   │ ノードの木 │ 上面 │ 正面                │ インスペクタ   │
//   │ (階層)     │ ──────────────            │ ノード/材質/情報│
//   │            │ 側面 │ 立体                │               │
//   └────────────┴──────────────────────────┴───────────────┘
// =====================================================================

struct GLTFEditorWindow: View {
    @ObservedObject var state: GLTFEditorState
    @ObservedObject var renderVM: RenderViewModel
    @State private var quad = true
    @State private var showTimeline = true

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if state.doc == nil {
                emptyView
            } else {
                HSplitView {
                    GLTFOutlineView(state: state)
                        .frame(minWidth: 200, idealWidth: 240, maxWidth: 360)
                    VSplitView {
                        viewGrid.frame(minWidth: 400, minHeight: 300)
                        if showTimeline {
                            GLTFTimelineView(state: state)
                                .frame(minHeight: 110, idealHeight: 160, maxHeight: 320)
                        }
                    }
                    GLTFInspectorView(state: state)
                        .frame(minWidth: 290, idealWidth: 320, maxWidth: 420)
                }
            }
            if let m = state.message {
                Divider()
                Text(m).font(.caption).lineLimit(1).padding(4).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 1100, minHeight: 700)
        .onDisappear { state.stopPlay() }
        .background(shortcuts)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            // Finder からファイルをドロップして開く
            guard let p = providers.first else { return false }
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url = url { Task { @MainActor in state.open(url: url) } }
            }
            return true
        }
    }

    private var emptyView: some View {
        VStack(spacing: 14) {
            Image(systemName: "shippingbox").font(.system(size: 48)).foregroundStyle(.secondary)
            Text(loc("glTF / GLB ファイルを開いてください")).font(.title3)
            Text(loc("ここにファイルをドロップしても開けます")).foregroundStyle(.secondary)
            HStack {
                Button(loc("開く…")) { openFile() }.controlSize(.large)
                Button(loc("新規作成")) { state.newDocument() }.controlSize(.large)
            }
            if state.isLoading { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var viewGrid: some View {
        if quad {
            VStack(spacing: 2) {
                HStack(spacing: 2) { viewport(.top); viewport(.front) }
                HStack(spacing: 2) { viewport(.right); viewport(.perspective) }
            }
            .background(Color.black.opacity(0.5))
        } else {
            viewport(.perspective)
        }
    }

    private func viewport(_ kind: ViewKind) -> some View {
        GLTFViewport(state: state, kind: kind)
            .overlay(alignment: .topLeading) {
                Text(kind.localizedName).font(.caption.bold()).foregroundStyle(.white.opacity(0.8))
                    .padding(4).background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 4)).padding(6)
                    .allowsHitTesting(false)
            }
    }

    // MARK: ツールバー
    private var toolbar: some View {
        HStack(spacing: 10) {
            Button { newFile() } label: { Label(loc("新規"), systemImage: "doc.badge.plus") }
                .help(loc("空の glTF を作り、図形を追加して作る"))
            Button { openFile() } label: { Label(loc("開く"), systemImage: "folder") }
            Button { save(as: false) } label: { Label(loc("保存"), systemImage: "square.and.arrow.down") }
                .keyboardShortcut("s").disabled(state.doc == nil)
            Button { save(as: true) } label: { Label(loc("別名で保存"), systemImage: "square.and.arrow.down.on.square") }
                .keyboardShortcut("s", modifiers: [.command, .shift]).disabled(state.doc == nil)
                .help(loc(".glb (1ファイル) または .gltf (+.bin) で保存"))

            addMenu

            Divider().frame(height: 18)
            Button { state.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!state.canUndo).keyboardShortcut("z").help(loc("元に戻す (⌘Z)"))
            Button { state.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!state.canRedo).keyboardShortcut("z", modifiers: [.command, .shift]).help(loc("やり直す (⇧⌘Z)"))

            Divider().frame(height: 18)
            Picker("", selection: $state.tool) {
                ForEach(ToolMode.allCases, id: \.self) { Label($0.localizedName, systemImage: $0.icon).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 230)
            Toggle(loc("ワイヤーフレーム"), isOn: $state.wireframe).toggleStyle(.checkbox)
            Button { state.requestFrame(state.selection) } label: { Label(loc("フォーカス"), systemImage: "scope") }
                .help(loc("選択物 (なければ全体) に視点を合わせる (F)"))

            Spacer()
            if state.isLoading { ProgressView().controlSize(.small) }
            Picker("", selection: $quad) {
                Text(loc("4分割")).tag(true)
                Text(loc("立体のみ")).tag(false)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 140)
            Toggle(loc("タイムライン"), isOn: $showTimeline).toggleStyle(.checkbox)
            Button { state.sendToRenderer(renderVM) } label: { Label(loc("レンダリングへ"), systemImage: "camera.filters") }
                .disabled(state.doc == nil)
                .help(loc("編集中のモデル (非表示のノードを除く) をメイン画面でレイトレーシング"))
        }
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    /// キーボードショートカット: I = キー挿入, スペース = 再生/停止
    private var shortcuts: some View {
        Group {
            // I (キー挿入) と スペース (再生) は 3D ビューのキー操作で受ける (入力欄で文字が打てなくならないように)
            EmptyView()
        }
        .opacity(0).frame(width: 0, height: 0)
        .disabled(state.doc == nil)
    }

    /// 図形の追加メニュー (細かさも選べる)
    private var addMenu: some View {
        Menu {
            Section(loc("基本図形")) {
                ForEach(PrimitiveKind.allCases) { k in
                    Button { state.addPrimitive(k) } label: { Label(k.localizedName, systemImage: k.icon) }
                }
            }
            Section(loc("光源")) {
                ForEach(GLTFEditorState.LightKind.allCases) { k in
                    Button { state.addLight(k) } label: { Label(k.localizedName, systemImage: k.icon) }
                }
            }
            Section(loc("視点")) {
                Button { state.addCameraFromView() } label: { Label(loc("今の立体ビューの視点にカメラを追加"), systemImage: "camera") }
            }
            Picker(loc("図形の細かさ"), selection: $state.primitiveDetail) {
                Text(loc("粗い (8)")).tag(8)
                Text(loc("普通 (16)")).tag(16)
                Text(loc("細かい (32)")).tag(32)
                Text(loc("とても細かい (64)")).tag(64)
            }
        } label: {
            Label(loc("追加"), systemImage: "plus.circle")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help(loc("基本図形・光源・カメラ (視点) を追加"))
    }

    private func newFile() {
        if state.isDirty && !confirmDiscard() { return }
        state.newDocument()
    }

    private var gltfTypes: [UTType] { ["gltf", "glb"].compactMap { UTType(filenameExtension: $0) } }

    private func openFile() {
        if state.isDirty && !confirmDiscard() { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = gltfTypes
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.open(url: url)
    }

    private func save(as saveAs: Bool) {
        guard let cur = state.fileURL else { return }
        if !saveAs && !state.isUntitled {
            // 上書きの前に確認 (上書き / 別名で保存 / キャンセル)
            switch SaveConfirm.askOverwrite(name: cur.lastPathComponent) {
            case .overwrite: state.save(to: cur); return
            case .saveAs: break
            case .cancel: return
            }
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = gltfTypes
        panel.nameFieldStringValue = state.isUntitled ? "model.glb" : cur.deletingPathExtension().lastPathComponent + "-edit.glb"
        panel.message = loc("拡張子 .glb なら 1 ファイル、.gltf なら .bin と 2 ファイルで保存します (画像は中に埋め込みます)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.save(to: url)
    }

    /// 保存していない変更があるとき: 保存 / 保存しない / キャンセル。続けてよければ true
    private func confirmDiscard() -> Bool {
        switch SaveConfirm.askUnsaved(name: state.fileURL?.lastPathComponent ?? loc("編集中のモデル")) {
        case .save:
            save(as: state.isUntitled)
            return !state.isDirty
        case .discard: return true
        case .cancel: return false
        }
    }
}

// MARK: - ノードの木 (アウトライナ)
struct GLTFOutlineView: View {
    @ObservedObject var state: GLTFEditorState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(loc("ノード")).font(.headline)
                Spacer()
                Button { state.expandAll(true) } label: { Image(systemName: "plus.square") }.help(loc("すべて開く"))
                Button { state.expandAll(false) } label: { Image(systemName: "minus.square") }.help(loc("すべて閉じる"))
            }
            .buttonStyle(.borderless)
            .padding(8)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(state.outlineRows()) { row in
                            rowView(row).id(row.id)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: state.selection) { _, s in
                    if let s = s { withAnimation { proxy.scrollTo(s, anchor: .center) } }
                }
            }
        }
    }

    private func rowView(_ row: GLTFEditorState.Row) -> some View {
        let d = state.doc
        let selected = state.selection == row.id
        let hidden = state.hidden.contains(row.id)
        let hasMesh = d.flatMap { GLTFDocument.int($0.node(row.id)["mesh"]) } != nil
        let isLight = d?.lightIndex(node: row.id) != nil
        let isCamera = d?.cameraIndex(node: row.id) != nil
        let icon = isLight ? "lightbulb" : (isCamera ? "camera" : (hasMesh ? "cube" : "folder"))
        let iconColor: Color = isLight ? .yellow : (isCamera ? .cyan : (hasMesh ? .orange : .secondary))
        return HStack(spacing: 4) {
            Color.clear.frame(width: CGFloat(row.depth) * 14, height: 1)
            if row.hasChildren {
                Button {
                    if state.expanded.contains(row.id) { state.expanded.remove(row.id) } else { state.expanded.insert(row.id) }
                } label: {
                    Image(systemName: state.expanded.contains(row.id) ? "chevron.down" : "chevron.right")
                        .font(.caption2).frame(width: 12)
                }
                .buttonStyle(.plain)
            } else {
                Color.clear.frame(width: 12, height: 1)
            }
            Image(systemName: icon)
                .foregroundStyle(selected ? Color.white : iconColor).frame(width: 16)
            Text(d?.nodeName(row.id) ?? "").lineLimit(1)
                .foregroundStyle(selected ? Color.white : (hidden ? Color.secondary : Color.primary))
            Spacer(minLength: 4)
            Button { state.toggleHidden(row.id) } label: {
                Image(systemName: hidden ? "eye.slash" : "eye").foregroundStyle(selected ? .white : .secondary)
            }
            .buttonStyle(.plain)
            .help(hidden ? loc("表示する") : loc("非表示 (保存時は残り、レンダリングでは除かれます)"))
        }
        .font(.callout)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(selected ? Color.accentColor : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { state.select(row.id) }
        .contextMenu {
            Button(loc("フォーカス")) { state.select(row.id); state.requestFrame(row.id) }
            Button(loc("複製")) { state.duplicateNode(row.id) }
            Button(hidden ? loc("表示する") : loc("非表示にする")) { state.toggleHidden(row.id) }
            Divider()
            Button(loc("削除"), role: .destructive) { state.deleteNode(row.id) }
        }
    }
}

// MARK: - インスペクタ
struct GLTFInspectorView: View {
    @ObservedObject var state: GLTFEditorState

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $state.inspectorTab) {
                ForEach(GLTFEditorState.Tab.allCases, id: \.self) { Text($0.localizedName).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().padding(8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch state.inspectorTab {
                    case .node: GLTFNodeInspector(state: state)
                    case .material: GLTFMaterialInspector(state: state)
                    case .info: GLTFInfoView(state: state)
                    }
                }
                .padding(10)
            }
        }
    }
}

// MARK: ノード
struct GLTFNodeInspector: View {
    @ObservedObject var state: GLTFEditorState

    var body: some View {
        if let i = state.selection, let d = state.doc {
            VStack(alignment: .leading, spacing: 10) {
                Text(loc("名前")).font(.caption).foregroundStyle(.secondary)
                TextField(loc("名前"), text: Binding(get: { d.nodeName(i) }, set: { state.rename(i, $0) }))
                    .textFieldStyle(.roundedBorder)

                GroupBox(loc("変換 (親から見た位置)")) {
                    VStack(alignment: .leading, spacing: 8) {
                        VecField(title: loc("位置"), value: translation(i), step: 0.01)
                        VecField(title: loc("回転 (度)"), value: rotation(i), step: 0.5)
                        VecField(title: loc("拡大率"), value: scale(i), step: 0.01)
                        HStack {
                            Button(loc("リセット")) { state.resetTransform(i) }
                            Spacer()
                            Button(loc("一様に ×2")) { var v = state.trs(i); v.s *= 2; state.setTRS(i, v, coalescing: "s2") }
                            Button("÷2") { var v = state.trs(i); v.s /= 2; state.setTRS(i, v, coalescing: "s2") }
                        }
                        .controlSize(.small)
                    }
                    .padding(4)
                }

                if d.lightIndex(node: i) != nil { GLTFLightPanel(state: state, node: i) }
                if d.cameraIndex(node: i) != nil { GLTFCameraPanel(state: state, node: i) }

                if GLTFDocument.int(d.node(i)["mesh"]) != nil {
                    GLTFFFDPanel(state: state, node: i)
                }

                if let mi = GLTFDocument.int(d.node(i)["mesh"]) {
                    GroupBox(loc("メッシュ: \(meshName(d, mi))")) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(loc("三角形 \(d.triangleCount(mesh: mi))  /  プリミティブ \(d.primitiveCount(mesh: mi))"))
                                .font(.caption).foregroundStyle(.secondary)
                            ForEach(0..<d.primitiveCount(mesh: mi), id: \.self) { pi in
                                primitiveRow(d, mi, pi)
                            }
                        }
                        .padding(4)
                    }
                }

                HStack {
                    Button { state.duplicateNode(i) } label: { Label(loc("複製"), systemImage: "plus.square.on.square") }
                    Button { state.toggleHidden(i) } label: {
                        Label(state.hidden.contains(i) ? loc("表示") : loc("非表示"), systemImage: "eye")
                    }
                    Spacer()
                    Button(role: .destructive) { state.deleteNode(i) } label: { Label(loc("削除"), systemImage: "trash") }
                }
                .controlSize(.small)
            }
            // 以前はここで .id(state.revision) を付けて、値が変わるたびに作り直していた。
            // そのため 1 文字入力・1 回の値の変更ごとに入力欄が作り直されて、続けて入力できなかった (光源・名前など)。
            // state を @ObservedObject で見ているので、作り直さなくても最新の値が表示される。
        } else {
            Text(loc("3D ビューかノード一覧で選択してください")).foregroundStyle(.secondary)
        }
    }

    private func meshName(_ d: GLTFDocument, _ mi: Int) -> String {
        (d.meshes.indices.contains(mi) ? d.meshes[mi]["name"] as? String : nil) ?? "#\(mi)"
    }

    /// プリミティブ 1 つ = 材質の割り当て欄
    private func primitiveRow(_ d: GLTFDocument, _ mi: Int, _ pi: Int) -> some View {
        let prims = GLTFDocument.dicts(d.meshes[mi]["primitives"])
        let cur = GLTFDocument.int(prims[pi]["material"]) ?? -1
        return HStack {
            Text(loc("部品 \(pi)")).font(.caption)
            Picker("", selection: Binding(get: { cur }, set: { state.setPrimitiveMaterial(mesh: mi, prim: pi, material: $0) })) {
                Text(loc("(なし)")).tag(-1)
                ForEach(0..<d.materials.count, id: \.self) { m in Text(materialName(d, m)).tag(m) }
            }
            .labelsHidden()
            Button { if cur >= 0 { state.selectedMaterial = cur; state.inspectorTab = .material } } label: {
                Image(systemName: "paintpalette")
            }
            .buttonStyle(.borderless).help(loc("この材質を編集")).disabled(cur < 0)
        }
    }

    // 位置・回転・拡大の Binding (書き込みは state を通す → 元に戻す・画面反映)
    private func translation(_ i: Int) -> Binding<Vec3> {
        Binding(get: { state.trs(i).t },
                set: { var v = state.trs(i); v.t = $0; state.setTRS(i, v, coalescing: "t\(i)") })
    }
    private func rotation(_ i: Int) -> Binding<Vec3> {
        Binding(get: { GLTFDocument.eulerDegrees(from: state.trs(i).r) },
                set: { var v = state.trs(i); v.r = GLTFDocument.quat(fromEulerDegrees: $0); state.setTRS(i, v, coalescing: "r\(i)") })
    }
    private func scale(_ i: Int) -> Binding<Vec3> {
        Binding(get: { state.trs(i).s },
                set: { var v = state.trs(i); v.s = $0; state.setTRS(i, v, coalescing: "s\(i)") })
    }
}

func materialName(_ d: GLTFDocument, _ m: Int) -> String {
    if d.materials.indices.contains(m), let n = d.materials[m]["name"] as? String, !n.isEmpty { return "\(m): \(n)" }
    return loc("材質 \(m)")
}

// MARK: 材質
struct GLTFMaterialInspector: View {
    @ObservedObject var state: GLTFEditorState

    var body: some View {
        if let d = state.doc {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Picker(loc("材質"), selection: $state.selectedMaterial) {
                        ForEach(0..<d.materials.count, id: \.self) { m in Text(materialName(d, m)).tag(m) }
                    }
                    Button { if let m = state.addMaterial() { state.selectedMaterial = m } } label: { Image(systemName: "plus") }
                        .help(loc("材質を追加"))
                }
                if d.materials.indices.contains(state.selectedMaterial) {
                    editor(state.selectedMaterial)
                        .id(state.selectedMaterial)          // 材質を切り替えたときだけ作り直す
                } else {
                    Text(loc("材質がありません")).foregroundStyle(.secondary)
                }
            }
        }
    }

    private let pbr = "pbrMetallicRoughness"

    @ViewBuilder
    private func editor(_ m: Int) -> some View {
        TextField(loc("名前"), text: Binding(get: { state.materialValue(m, ["name"]) as? String ?? "" },
                                       set: { state.setMaterialValue(m, ["name"], $0) }))
            .textFieldStyle(.roundedBorder)

        GroupBox(loc("基本 (PBR)")) {
            VStack(alignment: .leading, spacing: 8) {
                ColorField(title: loc("ベースカラー (表示色)"), value: baseColor(m))
                SliderField(title: loc("不透明度"), value: baseAlpha(m))
                SliderField(title: loc("金属度"), value: number(m, [pbr, "metallicFactor"], 1))
                SliderField(title: loc("粗さ"), value: number(m, [pbr, "roughnessFactor"], 1))
                textureRow(m, loc("ベースカラー画像"), [pbr, "baseColorTexture"])
                textureRow(m, loc("金属/粗さ画像"), [pbr, "metallicRoughnessTexture"])
                textureRow(m, loc("法線マップ"), ["normalTexture"])
                textureRow(m, loc("環境遮蔽 (AO)"), ["occlusionTexture"])
            }
            .padding(4)
        }

        GroupBox(loc("発光")) {
            VStack(alignment: .leading, spacing: 8) {
                ColorField(title: loc("発光色 (表示色)"), value: emissive(m))
                NumField(label: loc("強さ"), value: number(m, ["extensions", "KHR_materials_emissive_strength", "emissiveStrength"], 1),
                         step: 0.05, labelWidth: 40)
                textureRow(m, loc("発光画像"), ["emissiveTexture"])
            }
            .padding(4)
        }

        GroupBox(loc("透明・ガラス")) {
            VStack(alignment: .leading, spacing: 8) {
                Picker(loc("透明の扱い"), selection: Binding(
                    get: { state.materialValue(m, ["alphaMode"]) as? String ?? "OPAQUE" },
                    set: { state.setMaterialValue(m, ["alphaMode"], $0 == "OPAQUE" ? nil : $0, coalescing: false) })) {
                    Text(loc("不透明")).tag("OPAQUE")
                    Text(loc("切り抜き (MASK)")).tag("MASK")
                    Text(loc("半透明 (BLEND)")).tag("BLEND")
                }
                if (state.materialValue(m, ["alphaMode"]) as? String) == "MASK" {
                    SliderField(title: loc("しきい値"), value: number(m, ["alphaCutoff"], 0.5))
                }
                SliderField(title: loc("透過 (ガラス)"), value: number(m, ["extensions", "KHR_materials_transmission", "transmissionFactor"], 0))
                NumField(label: loc("屈折率"), value: number(m, ["extensions", "KHR_materials_ior", "ior"], 1.5), step: 0.01, labelWidth: 50)
                Toggle(loc("両面を描く"), isOn: Binding(get: { state.materialValue(m, ["doubleSided"]) as? Bool ?? false },
                                                  set: { state.setMaterialValue(m, ["doubleSided"], $0 ? true : nil, coalescing: false) }))
            }
            .padding(4)
        }

        GroupBox(loc("クリアコート (車の塗装など)")) {
            VStack(alignment: .leading, spacing: 8) {
                SliderField(title: loc("強さ"), value: number(m, ["extensions", "KHR_materials_clearcoat", "clearcoatFactor"], 0))
                SliderField(title: loc("粗さ"), value: number(m, ["extensions", "KHR_materials_clearcoat", "clearcoatRoughnessFactor"], 0))
            }
            .padding(4)
        }
    }

    // ---------- Binding (数値) ----------
    private func number(_ m: Int, _ path: [String], _ def: Double) -> Binding<Double> {
        Binding(get: { GLTFDocument.dbl(state.materialValue(m, path)) ?? def },
                set: { state.setMaterialValue(m, path, $0) })
    }

    /// glTF の色係数はリニア値。画面ではなじみのある表示色 (sRGB) で編集し、保存時にリニアへ戻す
    private func baseColor(_ m: Int) -> Binding<Vec3> {
        Binding(get: {
            let c = GLTFDocument.dbls(state.materialValue(m, [pbr, "baseColorFactor"])) ?? [1, 1, 1, 1]
            return Vec3(GLTFEditorColor.toSRGB(c[0]), GLTFEditorColor.toSRGB(c[1]), GLTFEditorColor.toSRGB(c[2]))
        }, set: { v in
            let c = GLTFDocument.dbls(state.materialValue(m, [pbr, "baseColorFactor"])) ?? [1, 1, 1, 1]
            state.setMaterialValue(m, [pbr, "baseColorFactor"],
                                   [GLTFEditorColor.toLinear(v.x), GLTFEditorColor.toLinear(v.y), GLTFEditorColor.toLinear(v.z),
                                    c.count > 3 ? c[3] : 1])
        })
    }

    private func baseAlpha(_ m: Int) -> Binding<Double> {
        Binding(get: { (GLTFDocument.dbls(state.materialValue(m, [pbr, "baseColorFactor"])) ?? [1, 1, 1, 1]).last ?? 1 },
                set: { a in
                    var c = GLTFDocument.dbls(state.materialValue(m, [pbr, "baseColorFactor"])) ?? [1, 1, 1, 1]
                    if c.count < 4 { c = [1, 1, 1, 1] }
                    c[3] = a
                    state.setMaterialValue(m, [pbr, "baseColorFactor"], c)
                })
    }

    private func emissive(_ m: Int) -> Binding<Vec3> {
        Binding(get: {
            let e = GLTFDocument.dbls(state.materialValue(m, ["emissiveFactor"])) ?? [0, 0, 0]
            return e.count == 3 ? Vec3(GLTFEditorColor.toSRGB(e[0]), GLTFEditorColor.toSRGB(e[1]), GLTFEditorColor.toSRGB(e[2])) : .zero
        }, set: { v in
            let lin = [GLTFEditorColor.toLinear(v.x), GLTFEditorColor.toLinear(v.y), GLTFEditorColor.toLinear(v.z)]
            state.setMaterialValue(m, ["emissiveFactor"], lin == [0, 0, 0] ? nil : lin)
        })
    }

    // ---------- テクスチャ欄 ----------
    private func textureRow(_ m: Int, _ title: String, _ path: [String]) -> some View {
        let info = state.materialValue(m, path) as? [String: Any]
        let ti = GLTFDocument.int(info?["index"])
        let ii = ti.flatMap { state.doc?.imageIndex(texture: $0) }
        let name = ii.flatMap { state.doc?.imageName($0) } ?? loc("なし")
        return HStack(spacing: 6) {
            if let ii = ii, let d = state.doc, let img = state.builder.image(index: ii, doc: d) {
                Image(decorative: img, scale: 1).resizable().interpolation(.medium)
                    .frame(width: 28, height: 28).clipShape(RoundedRectangle(cornerRadius: 3))
            } else {
                RoundedRectangle(cornerRadius: 3).stroke(.secondary.opacity(0.5)).frame(width: 28, height: 28)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.caption)
                Text(name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button(loc("変更…")) { chooseImage(m, path) }.controlSize(.small)
            Button { state.setMaterialValue(m, path, nil, coalescing: false) } label: { Image(systemName: "xmark.circle") }
                .buttonStyle(.borderless).disabled(ti == nil).help(loc("テクスチャを外す"))
        }
    }

    private func chooseImage(_ m: Int, _ path: [String]) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg] + [UTType(filenameExtension: "webp")].compactMap { $0 }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.setMaterialTexture(m, slot: path, file: url)
    }
}

// MARK: 情報
struct GLTFInfoView: View {
    @ObservedObject var state: GLTFEditorState

    var body: some View {
        if let d = state.doc {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(d.stats.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .top) {
                        Text(row.0).font(.caption).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                        Text(row.1).font(.caption).textSelection(.enabled)
                        Spacer()
                    }
                }
                Divider()
                Text(loc("このエディタはノードの配置・名前・材質・テクスチャを編集します。頂点・アニメーション・スキンなどのデータは変更せず、そのまま保存されます。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}


// MARK: - 自由変形 (FFD) のパネル
struct GLTFFFDPanel: View {
    @ObservedObject var state: GLTFEditorState
    let node: Int

    var body: some View {
        GroupBox(loc("自由変形 (格子で形を変える)")) {
            VStack(alignment: .leading, spacing: 8) {
                if let f = state.ffd, f.node == node {
                    Text(loc("黄色い制御点をドラッグ (立体ビューは床に平行、Shift で上下)。クリックで選ぶと下で座標を入力できます。"))
                        .font(.caption).foregroundStyle(.secondary)
                    if let k = f.selected {
                        VecField(title: loc("制御点 \(k) の位置"), value: pointBinding(k), step: 0.01)
                    }
                    Text(loc("ひな形 (何回でも重ねられます)")).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button(loc("ねじる +")) { state.applyFFDPreset(.twist(30)) }
                        Button("−") { state.applyFFDPreset(.twist(-30)) }
                        Spacer()
                        Button(loc("先細り")) { state.applyFFDPreset(.taper(0.75)) }
                        Button(loc("先太り")) { state.applyFFDPreset(.taper(1.3)) }
                    }
                    HStack {
                        Button(loc("曲げ ↑")) { state.applyFFDPreset(.bend(0.2)) }
                        Button("↓") { state.applyFFDPreset(.bend(-0.2)) }
                        Spacer()
                        Button(loc("膨らむ")) { state.applyFFDPreset(.bulge(0.25)) }
                        Button(loc("へこむ")) { state.applyFFDPreset(.bulge(-0.2)) }
                    }
                    HStack {
                        Button(loc("格子をリセット")) { state.applyFFDPreset(.reset) }
                        Spacer()
                        Button(loc("取り消し")) { state.endFFD(apply: false) }
                        Button(loc("適用")) { state.endFFD(apply: true) }.buttonStyle(.borderedProminent)
                    }
                } else if state.ffd != nil {
                    Text(loc("別のノードを自由変形中です")).font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker(loc("格子の細かさ"), selection: $state.ffdResolution) {
                        Text(loc("2×2×2 (8点)")).tag(1)
                        Text(loc("3×3×3 (27点)")).tag(2)
                        Text(loc("4×4×4 (64点)")).tag(3)
                        Text(loc("5×5×5 (125点)")).tag(4)
                    }
                    Button { state.beginFFD() } label: { Label(loc("自由変形を開始"), systemImage: "cube.transparent") }
                    Text(loc("ポリゴンが細かいほどなめらかに曲がります。図形を追加するときの「細かさ」で調整できます。"))
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .controlSize(.small)
            .padding(4)
        }
    }

    /// 制御点の座標 (ノードのローカル座標) の数値入力
    private func pointBinding(_ k: Int) -> Binding<Vec3> {
        Binding(get: {
            let p = state.ffdPoint(k) ?? .zero
            return Vec3(Double(p.x), Double(p.y), Double(p.z))
        }, set: { v in
            state.moveFFDPoint(k, to: SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)))
        })
    }
}


// MARK: - 光源のパネル
struct GLTFLightPanel: View {
    @ObservedObject var state: GLTFEditorState
    let node: Int

    var body: some View {
        GroupBox(loc("光源 (KHR_lights_punctual)")) {
            VStack(alignment: .leading, spacing: 8) {
                Picker(loc("種類"), selection: Binding(
                    get: { state.lightValue(node, ["type"]) as? String ?? "point" },
                    set: { t in
                        state.setLightValue(node, ["type"], t)
                        if t == "spot" && state.lightValue(node, ["spot"]) == nil {
                            state.setLightValue(node, ["spot"], ["innerConeAngle": 0.0, "outerConeAngle": Double.pi / 6])
                        }
                    })) {
                    Text(loc("平行光源 (太陽)")).tag("directional")
                    Text(loc("点光源 (電球)")).tag("point")
                    Text(loc("スポットライト")).tag("spot")
                }
                ColorField(title: loc("色 (表示色)"), value: color)
                NumField(label: loc("強さ"), value: number(["intensity"], 1), step: 0.05, labelWidth: 40)
                let type = state.lightValue(node, ["type"]) as? String ?? "point"
                if type == "spot" {
                    NumField(label: loc("照らす角度 (度)"), value: angle(["spot", "outerConeAngle"], 45), step: 0.5, labelWidth: 100)
                    NumField(label: loc("芯の角度 (度)"), value: angle(["spot", "innerConeAngle"], 0, min: 0), step: 0.5, labelWidth: 100)
                }
                if type != "point" {
                    GLTFAimFields(state: state, node: node, title: loc("光の向き"), showRoll: false)
                }
                if type != "directional" {
                    NumField(label: loc("届く距離 (0=無限)"), value: number(["range"], 0), step: 0.05, labelWidth: 110)
                }
                Text(type == "directional"
                     ? loc("向きは黄色い線の方向 (回転ツールで変更)。位置は影響しません。単位: lux")
                     : (type == "spot" ? loc("黄色い線の方向を照らします。単位: カンデラ") : loc("全方向を照らします。単位: カンデラ")))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .controlSize(.small).padding(4)
        }
    }

    private func number(_ path: [String], _ def: Double) -> Binding<Double> {
        Binding(get: { GLTFDocument.dbl(state.lightValue(node, path)) ?? def },
                set: { v in state.setLightValue(node, path, (path == ["range"] && v <= 0) ? nil : max(0, v)) })
    }
    private func angle(_ path: [String], _ defDeg: Double, min lo: Double = 1) -> Binding<Double> {
        Binding(get: { (GLTFDocument.dbl(state.lightValue(node, path)) ?? defDeg * .pi / 180) * 180 / .pi },
                set: { state.setLightValue(node, path, Swift.min(Swift.max($0, lo), 89) * .pi / 180) })
    }
    private var color: Binding<Vec3> {
        Binding(get: {
            let c = GLTFDocument.dbls(state.lightValue(node, ["color"])) ?? [1, 1, 1]
            return c.count == 3 ? Vec3(GLTFEditorColor.toSRGB(c[0]), GLTFEditorColor.toSRGB(c[1]), GLTFEditorColor.toSRGB(c[2]))
                                : Vec3(1, 1, 1)
        }, set: { v in
            state.setLightValue(node, ["color"], [GLTFEditorColor.toLinear(v.x), GLTFEditorColor.toLinear(v.y),
                                                  GLTFEditorColor.toLinear(v.z)])
        })
    }
}

// MARK: - カメラ (視点) のパネル
struct GLTFCameraPanel: View {
    @ObservedObject var state: GLTFEditorState
    let node: Int

    var body: some View {
        GroupBox(loc("カメラ (視点)")) {
            VStack(alignment: .leading, spacing: 8) {
                NumField(label: loc("縦の画角 (度)"), value: Binding(
                    get: { (GLTFDocument.dbl(state.cameraValue(node, ["perspective", "yfov"])) ?? 0.7) * 180 / .pi },
                    set: { state.setCameraValue(node, ["perspective", "yfov"], min(max($0, 5), 150) * .pi / 180) }),
                         step: 0.5, labelWidth: 90)
                GLTFAimFields(state: state, node: node, title: loc("カメラの向き"), showRoll: true)
                NumField(label: loc("手前の限界"), value: Binding(
                    get: { GLTFDocument.dbl(state.cameraValue(node, ["perspective", "znear"])) ?? 0.01 },
                    set: { state.setCameraValue(node, ["perspective", "znear"], max($0, 1e-4)) }),
                         step: 0.001, labelWidth: 90)
                HStack {
                    Button { state.lookThroughCamera(node) } label: { Label(loc("このカメラから見る"), systemImage: "eye") }
                    Spacer()
                    Button { moveToView() } label: { Label(loc("今の視点に合わせる"), systemImage: "camera.viewfinder") }
                }
                Text(loc("立体ビューで見え方を確認できます。レンダリングでは最初のカメラの視点が使われます。"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .controlSize(.small).padding(4)
        }
    }

    /// カメラノードを、今の立体ビューの位置・向きへ動かす (親の変換は無い前提で根のノードに対して)
    private func moveToView() {
        var v = state.trs(node)
        let eye = state.perspectiveEye, target = state.perspectiveTarget
        v.t = eye
        v.r = GLTFDocument.lookRotation(forward: target - eye)
        state.setTRS(node, v, coalescing: "camview\(node)")
    }
}


// MARK: - 向きの数値入力 (光源・カメラ共通)
/// ノードの「前 (-Z)」の向きを、方位角・仰角 (度) と傾き (ロール) で入力する。
/// 方位: +Z 側から見て 0°・右回り / 仰角: 上向きがプラス (真下 = -90°)
struct GLTFAimFields: View {
    @ObservedObject var state: GLTFEditorState
    let node: Int
    let title: String
    var showRoll = true

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(loc("\(title) (方位・仰角\(showRoll ? loc("・傾き") : "") / 度)")).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                NumField(label: loc("方位"), value: component(0), step: 0.5, labelColor: .orange, labelWidth: 26)
                NumField(label: loc("仰角"), value: component(1), step: 0.5, labelColor: .orange, labelWidth: 26)
                if showRoll {
                    NumField(label: loc("傾き"), value: component(2), step: 0.5, labelColor: .orange, labelWidth: 26)
                }
            }
        }
    }

    /// 前の向き f から、傾き 0 の右 (r0) と上 (u0)
    private func basis(_ f: SIMD3<Double>) -> (r0: SIMD3<Double>, u0: SIMD3<Double>) {
        var r = simd_cross(f, SIMD3(0, 1, 0))
        if simd_length(r) < 1e-6 { r = simd_cross(f, SIMD3(0, 0, -1)) }
        r = simd_normalize(r)
        return (r, simd_cross(r, f))
    }

    /// (方位, 仰角, 傾き)
    private var angles: SIMD3<Double> {
        let q = state.trs(node).r.normalized
        let f = simd_normalize(q.act(SIMD3<Double>(0, 0, -1)))
        let up = q.act(SIMD3<Double>(0, 1, 0))
        let b = basis(f)
        return SIMD3(atan2(f.x, f.z) * 180 / .pi,
                     asin(max(-1, min(1, f.y))) * 180 / .pi,
                     atan2(simd_dot(up, b.r0), simd_dot(up, b.u0)) * 180 / .pi)
    }

    private func component(_ k: Int) -> Binding<Double> {
        Binding(get: { angles[k] },
                set: { v in
                    var a = angles
                    a[k] = v
                    let az = a.x * .pi / 180, el = max(-89.9, min(89.9, a.y)) * .pi / 180, roll = a.z * .pi / 180
                    let f = SIMD3(cos(el) * sin(az), sin(el), cos(el) * cos(az))
                    let b = basis(f)
                    var trs = state.trs(node)
                    trs.r = GLTFDocument.lookRotation(forward: f, up: b.u0 * cos(roll) + b.r0 * sin(roll))
                    state.setTRS(node, trs, coalescing: "aim\(node)")
                })
    }
}
