import Foundation
import SwiftUI
import SceneKit
import simd

// =====================================================================
// GLTFEditorState.swift  — glTF エディタの状態 (シーンエディタの EditorState に相当)
// ---------------------------------------------------------------------
// ・文書 (GLTFDocument)・選択・ツール・表示設定を持ち、すべての画面が共有する
// ・編集はすべてここの関数を通す → 「元に戻す」と画面更新を 1 か所で扱える
// ・元に戻すは、glTF の JSON 全体のスナップショット (バイト列) を積む方式。
//   頂点などのバイナリは編集しないので JSON だけ保存すれば十分。
// =====================================================================

@MainActor
final class GLTFEditorState: ObservableObject {

    enum Tab: String, CaseIterable { case node = "ノード", material = "材質", info = "情報" }

    @Published private(set) var doc: GLTFDocument?
    @Published var selection: Int? {
        didSet { builder.showHighlight(selection) }
    }
    @Published var selectedMaterial = 0
    @Published var inspectorTab: Tab = .node
    @Published var tool: ToolMode = .move
    @Published var wireframe = false
    @Published private(set) var hidden: Set<Int> = []
    @Published var expanded: Set<Int> = []
    @Published var isLoading = false
    @Published var isDirty = false
    @Published var message: String?
    /// 値が変わったことを画面に知らせるための番号 (JSON は @Published で監視できないため)
    @Published var revision = 0
    /// カメラを合わせ直す要求 (読み込み時・F キー)。frameTarget = nil なら全体
    @Published private(set) var frameRequest = 0
    private(set) var frameTarget: Int?

    let builder = GLTFSceneBuilder()

    /// 追加する図形の細かさ
    @Published var primitiveDetail = 16
    /// 自由変形の格子の分割数 (各軸)
    @Published var ffdResolution = 3

    // MARK: - 自由変形 (FFD) の作業中データ
    struct FFDSession {
        var node: Int
        var mesh: Int
        var lattice: FFDLattice
        var selected: Int?
        /// プリミティブごとの: 番号, 変形前の格子内位置 (0〜1), つながり, UV
        var prims: [(pi: Int, stu: [SIMD3<Float>], indices: [UInt32], uvs: [SIMD2<Float>])]
    }
    @Published private(set) var ffd: FFDSession?

    // MARK: - アニメーション (タイムライン) — 処理は GLTFAnimationEditing.swift
    /// 編集中の動き (glTF の animations[animationIndex] を読み込んだもの。保存時に書き戻す)
    @Published var clip = AnimClip()
    /// 現在時刻。変えると、動くノードがその時刻のポーズになる
    @Published var currentTime: Double = 0 { didSet { if oldValue != currentTime { applyPose() } } }
    @Published var isPlaying = false
    /// オートキー: 位置・回転・拡大を変えると、現在時刻にキーを自動で打つ
    @Published var autoKey = false
    @Published var animDuration: Double = 4
    @Published var animFPS: Double = 24
    /// 編集している glTF アニメーションの番号
    @Published var animationIndex = 0
    /// 動きを編集したか (true のときだけ保存時に glTF へ書き戻す。触っていない動きは元のまま残す)
    var clipEdited = false
    var playTimer: Timer?

    // MARK: - 元に戻す / やり直す
    private var undoStack: [Data] = []
    private var redoStack: [Data] = []
    private var lastKey: String?
    private var lastTime = Date.distantPast

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /// 元に戻す用: glTF の JSON と、編集中の動き (クリップ) を一緒に保存する
    private func snapshot() -> Data? {
        guard let d = doc else { return nil }
        var all: [String: Any] = ["doc": d.json, "duration": animDuration, "edited": clipEdited]
        if let cd = try? JSONEncoder().encode(clip), let co = try? JSONSerialization.jsonObject(with: cd) {
            all["clip"] = co
        }
        return try? JSONSerialization.data(withJSONObject: all)
    }

    /// 編集の直前に呼ぶ。coalescing が同じで 0.6 秒以内の連続編集 (ドラッグ・スライダー) は 1 回分にまとめる
    func recordUndo(coalescing key: String? = nil) {
        let now = Date()
        if let k = key, k == lastKey, now.timeIntervalSince(lastTime) < 0.6 { lastTime = now; return }
        lastKey = key; lastTime = now
        guard let s = snapshot() else { return }
        undoStack.append(s)
        if undoStack.count > 60 { undoStack.removeFirst() }
        redoStack.removeAll()
        isDirty = true
    }

    func undo() {
        if ffd != nil { ffd = nil; builder.showFFD(node: nil, lattice: nil, selected: nil) }
        restore(from: &undoStack, pushTo: &redoStack)
    }
    func redo() {
        if ffd != nil { ffd = nil; builder.showFFD(node: nil, lattice: nil, selected: nil) }
        restore(from: &redoStack, pushTo: &undoStack)
    }

    private func restore(from: inout [Data], pushTo: inout [Data]) {
        guard let d = doc, let data = from.popLast(),
              let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let j = all["doc"] as? [String: Any] else { return }
        if let cur = snapshot() { pushTo.append(cur) }
        d.json = j
        if let co = all["clip"], let cd = try? JSONSerialization.data(withJSONObject: co),
           let c = try? JSONDecoder().decode(AnimClip.self, from: cd) {
            clip = c
        }
        if let dur = all["duration"] as? Double { animDuration = dur }
        if let e = all["edited"] as? Bool { clipEdited = e }
        lastKey = nil
        rebuild()
        isDirty = true
    }

    // MARK: - 開く・保存
    func open(url: URL) {
        isLoading = true
        message = loc("読み込み中: \(url.lastPathComponent)")
        Task {
            do {
                let d = try await Task.detached(priority: .userInitiated) { try GLTFDocument(url: url) }.value
                ffd = nil
                builder.resetCaches()
                doc = d
                hidden = []
                selection = nil
                selectedMaterial = 0
                undoStack.removeAll(); redoStack.removeAll()
                expanded = Set(d.rootNodes)
                animationIndex = 0
                loadClipFromDoc()
                rebuild()
                isDirty = false
                requestFrame(nil)
                message = loc("開きました: \(url.lastPathComponent)  (ノード \(d.nodes.count) / 材質 \(d.materials.count))")
            } catch {
                message = loc("読み込みエラー: \(error.localizedDescription)")
            }
            isLoading = false
        }
    }

    var fileURL: URL? { doc?.sourceURL }
    var isUntitled: Bool { doc?.isUntitled ?? false }

    /// 新規作成 (空の文書)
    func newDocument() {
        ffd = nil
        builder.resetCaches()                 // 前の文書の形が残らないように
        doc = GLTFDocument()
        hidden = []; selection = nil; selectedMaterial = 0
        undoStack.removeAll(); redoStack.removeAll()
        expanded = []
        animationIndex = 0
        loadClipFromDoc()
        rebuild()
        isDirty = false
        requestFrame(nil)
        message = loc("新規作成しました。「追加」から図形を置けます。")
    }

    // MARK: - 図形の追加
    func addPrimitive(_ kind: PrimitiveKind) {
        if doc == nil { newDocument() }
        guard let d = doc else { return }
        endFFD(apply: false)
        recordUndo()
        // 大きさは今のモデルに合わせる (空なら 1)
        let (lo, hi) = builder.modelBounds
        let empty = d.nodes.isEmpty
        let size: Float = empty ? 1 : max(0.05, simd_length(hi - lo) * 0.25)
        let mesh = GLTFPrimitives.make(kind, size: size, detail: primitiveDetail)
        // 図形ごとに専用の材質を作る (色を個別に変えられるように)
        var ms = d.materials
        var mat: [String: Any] = ["name": loc("\(kind.localizedName)の材質"),
                                  "pbrMetallicRoughness": ["baseColorFactor": [0.8, 0.8, 0.8, 1.0], "metallicFactor": 0.0,
                                                           "roughnessFactor": 0.5]]
        if kind == .plane { mat["doubleSided"] = true }
        ms.append(mat)
        d.setArray("materials", ms)
        let mi = d.addMesh(name: kind.localizedName, data: mesh, material: ms.count - 1)
        // 置く場所: 空なら原点、そうでなければ今のモデルの横 (重ならないように)
        let y = Double(size / 2) + (empty ? 0 : Double(lo.y))
        let pos = empty ? SIMD3<Double>(0, Double(size / 2), 0)
                        : SIMD3<Double>(Double(hi.x) + Double(size) * 0.8, y, Double((lo.z + hi.z) / 2))
        let node = d.addNode(name: kind.localizedName, mesh: mi, translation: pos, parent: nil)
        rebuild()
        select(node)
        selectedMaterial = ms.count - 1
        requestFrame(nil)
        message = loc("\(kind.localizedName)を追加しました (三角形 \(mesh.indices.count / 3))。インスペクタの「自由変形」で形を変えられます。")
    }

    // MARK: - 光源・カメラ (視点) の追加と編集
    /// 立体ビューの今の視点 (立体ビューが描画のたびに書き込む)。カメラの追加に使う
    var perspectiveEye = SIMD3<Double>(3, 2, 4)
    var perspectiveTarget = SIMD3<Double>(0, 0, 0)
    var perspectiveFov = 40.0
    /// 「このカメラから見る」要求 (立体ビューが受け取る)
    @Published private(set) var lookRequest = 0
    private(set) var lookPose: (eye: SIMD3<Double>, target: SIMD3<Double>, fov: Double)?

    enum LightKind: String, CaseIterable, Identifiable {
        case directional = "平行光源 (太陽)", point = "点光源 (電球)", spot = "スポットライト"
        var id: String { rawValue }
        var gltfType: String { self == .directional ? "directional" : (self == .point ? "point" : "spot") }
        var icon: String { self == .directional ? "sun.max" : (self == .point ? "lightbulb" : "flashlight.on.fill") }
    }

    func addLight(_ kind: LightKind) {
        if doc == nil { newDocument() }
        guard let d = doc else { return }
        endFFD(apply: false)
        recordUndo()
        let (lo, hi) = builder.modelBounds
        let c = SIMD3<Double>(Double(lo.x + hi.x) / 2, Double(lo.y + hi.y) / 2, Double(lo.z + hi.z) / 2)
        let r = max(Double(simd_length(hi - lo)) / 2, 0.5)
        let node: Int
        switch kind {
        case .directional:
            // 斜め上から照らす太陽。位置は目印を見やすくするためだけ (平行光源は位置に関係なく一様)
            let pos = c + SIMD3(r, r * 1.5, r)
            node = d.addLight(type: "directional", position: pos, forward: c - pos, intensity: 1)
        case .point:
            node = d.addLight(type: "point", position: c + SIMD3(0, r * 1.2, 0), forward: SIMD3(0, -1, 0),
                              intensity: max(1, r * r * 4))
        case .spot:
            let pos = c + SIMD3(-r, r * 1.5, r)
            node = d.addLight(type: "spot", position: pos, forward: c - pos, intensity: max(1, r * r * 8))
        }
        rebuild()
        select(node)
        message = loc("\(kind.localizedName)を追加しました。移動・回転ツールで位置と向きを、ノードタブで色と強さを変えられます。")
    }

    /// 立体ビューの今の視点にカメラを置く
    func addCameraFromView() {
        if doc == nil { newDocument() }
        guard let d = doc else { return }
        endFFD(apply: false)
        recordUndo()
        let node = d.addCamera(eye: perspectiveEye, target: perspectiveTarget, yfovDegrees: perspectiveFov)
        rebuild()
        select(node)
        message = loc("今の立体ビューの視点にカメラを追加しました。レンダリング時にこの視点が使われます (最初のカメラ)。")
    }

    /// 選択中のカメラノードの視点で、立体ビューを見る
    func lookThroughCamera(_ i: Int) {
        guard let d = doc, let ci = d.cameraIndex(node: i), d.cameras.indices.contains(ci) else { return }
        let w = d.worldMatrix(i)
        let eye = SIMD3<Double>(w.columns.3.x, w.columns.3.y, w.columns.3.z)
        var f = -SIMD3<Double>(w.columns.2.x, w.columns.2.y, w.columns.2.z)
        f = simd_length(f) > 1e-12 ? simd_normalize(f) : SIMD3(0, 0, -1)
        let (lo, hi) = builder.modelBounds
        let c = SIMD3<Double>(Double(lo.x + hi.x) / 2, Double(lo.y + hi.y) / 2, Double(lo.z + hi.z) / 2)
        let dist = max(0.1, simd_length(c - eye))
        let yfov = (GLTFDocument.dbl(GLTFDocument.dict(d.cameras[ci]["perspective"])?["yfov"]) ?? 0.7) * 180 / .pi
        lookPose = (eye, eye + f * dist, yfov)
        lookRequest += 1
    }

    /// 光源の値を書き換える (key は "color" / "intensity" / "range" / "spot.outerConeAngle" など)
    func lightValue(_ node: Int, _ path: [String]) -> Any? {
        guard let d = doc, let li = d.lightIndex(node: node), d.lights.indices.contains(li) else { return nil }
        return GLTFEditorState.getPath(d.lights[li], path)
    }
    func setLightValue(_ node: Int, _ path: [String], _ value: Any?) {
        guard let d = doc, let li = d.lightIndex(node: node) else { return }
        recordUndo(coalescing: "light\(li)/" + path.joined(separator: "/"))
        d.updateLight(li) { GLTFEditorState.setPath(&$0, path[...], value) }
        rebuild()
    }
    func cameraValue(_ node: Int, _ path: [String]) -> Any? {
        guard let d = doc, let ci = d.cameraIndex(node: node), d.cameras.indices.contains(ci) else { return nil }
        return GLTFEditorState.getPath(d.cameras[ci], path)
    }
    func setCameraValue(_ node: Int, _ path: [String], _ value: Any?) {
        guard let d = doc, let ci = d.cameraIndex(node: node) else { return }
        recordUndo(coalescing: "camera\(ci)/" + path.joined(separator: "/"))
        d.updateCamera(ci) { GLTFEditorState.setPath(&$0, path[...], value) }
        rebuild()
    }

    // MARK: - 自由変形 (FFD)
    /// 選択中のノードのメッシュを、制御点の格子で包む
    func beginFFD() {
        guard let d = doc, let i = selection, GLTFDocument.int(d.node(i)["mesh"]) != nil else {
            message = loc("メッシュを持つノードを選んでください")
            return
        }
        recordUndo()
        guard let mi = d.makeMeshUnique(node: i) else { return }
        // メッシュ全体 (全プリミティブ) の範囲を求める
        var prims: [(pi: Int, pos: [SIMD3<Float>], indices: [UInt32], uvs: [SIMD2<Float>])] = []
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for pi in 0..<d.primitiveCount(mesh: mi) {
            guard let p = d.primitive(mesh: mi, prim: pi), !p.indices.isEmpty else { continue }
            for v in p.positions { lo = pointwiseMin(lo, v); hi = pointwiseMax(hi, v) }
            prims.append((pi, p.positions, p.indices, p.uvs))
        }
        guard !prims.isEmpty else { message = loc("変形できる三角形がありません"); return }
        // 薄い方向 (平面など) にも少し厚みを持たせる。格子は少し大きめに包む
        let ext = hi - lo
        let pad = max(ext.x, max(ext.y, ext.z)) * 0.05
        lo -= SIMD3(repeating: pad); hi += SIMD3(repeating: pad)
        let r = max(1, min(ffdResolution, 6))
        let lat = FFDLattice(lo: lo, hi: hi, res: SIMD3(r, r, r))
        ffd = FFDSession(node: i, mesh: mi, lattice: lat, selected: nil,
                         prims: prims.map { p -> (pi: Int, stu: [SIMD3<Float>], indices: [UInt32], uvs: [SIMD2<Float>]) in
                             (p.pi, p.pos.map { lat.param(of: $0) }, p.indices, p.uvs)
                         })
        rebuild()
        updateFFDView()
        message = loc("自由変形: 黄色い制御点をドラッグして形を変え、「適用」で確定します")
    }

    /// 制御点を動かした結果を画面に出す (まだ文書には書き込まない)
    private func updateFFDView(previewOnly: Bool = false) {
        guard let f = ffd else { builder.showFFD(node: nil, lattice: nil, selected: nil); return }
        for p in f.prims {
            let pos = p.stu.map { f.lattice.deform($0) }
            let nrm = GLTFPrimitives.smoothNormals(positions: pos, indices: p.indices)
            builder.previewGeometry(node: f.node, prim: p.pi, positions: pos, normals: nrm, uvs: p.uvs, indices: p.indices)
        }
        builder.showFFD(node: f.node, lattice: f.lattice, selected: f.selected)
        revision += 1
    }

    func selectFFDPoint(_ k: Int?) {
        guard ffd != nil else { return }
        ffd?.selected = k
        builder.showFFD(node: ffd!.node, lattice: ffd!.lattice, selected: k)
        revision += 1
    }

    /// 制御点 k をノードのローカル座標 p へ動かす
    func moveFFDPoint(_ k: Int, to p: SIMD3<Float>) {
        guard var f = ffd, f.lattice.points.indices.contains(k) else { return }
        f.lattice.points[k] = p
        f.selected = k
        ffd = f
        updateFFDView()
    }

    func ffdPoint(_ k: Int) -> SIMD3<Float>? {
        guard let f = ffd, f.lattice.points.indices.contains(k) else { return nil }
        return f.lattice.points[k]
    }

    enum FFDPreset { case twist(Float), taper(Float), bend(Float), bulge(Float), reset }

    func applyFFDPreset(_ preset: FFDPreset) {
        guard var f = ffd else { return }
        switch preset {
        case .twist(let deg): f.lattice.twist(degrees: deg)
        case .taper(let k): f.lattice.taper(factor: k)
        case .bend(let a): f.lattice.bend(amount: a)
        case .bulge(let a): f.lattice.bulge(amount: a)
        case .reset: f.lattice.points = f.lattice.restPoints
        }
        ffd = f
        updateFFDView()
    }

    /// 自由変形を終える。apply = true なら変形結果で頂点データを書き換える
    func endFFD(apply: Bool) {
        guard let f = ffd, let d = doc else { ffd = nil; return }
        ffd = nil
        if apply {
            for p in f.prims {
                let pos = p.stu.map { f.lattice.deform($0) }
                let nrm = GLTFPrimitives.smoothNormals(positions: pos, indices: p.indices)
                d.replacePrimitiveGeometry(mesh: f.mesh, prim: p.pi, positions: pos, normals: nrm)
            }
            isDirty = true
            message = loc("自由変形を適用しました (元に戻す ⌘Z で戻せます)")
        } else {
            message = loc("自由変形を取り消しました")
        }
        builder.showFFD(node: nil, lattice: nil, selected: nil)
        rebuild()
    }


    /// 保存 (.glb なら 1 ファイル、.gltf なら JSON + .bin)
    func save(to url: URL) {
        guard let d = doc else { return }
        stopPlay()
        commitClipToDoc()
        do {
            try d.save(to: url)
            try d.adopt(savedURL: url)
            isDirty = false
            rebuild()
            message = loc("保存しました: \(url.lastPathComponent)")
        } catch {
            message = loc("保存エラー: \(error.localizedDescription)")
        }
    }

    /// 非表示ノードを除いた GLB を一時ファイルに書き、メイン画面のレンダラで開く
    func sendToRenderer(_ vm: RenderViewModel) {
        guard let d = doc else { return }
        stopPlay()
        commitClipToDoc()
        let name = d.sourceURL.deletingPathExtension().lastPathComponent
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-edit.glb")
        do {
            try d.save(to: url, excluding: hidden)
            vm.loadScene(from: url)
            message = loc("メイン画面へ送りました。メイン画面でプレビュー・レンダリングできます。")
        } catch {
            message = loc("書き出しエラー: \(error.localizedDescription)")
        }
    }

    // MARK: - 画面の更新
    func rebuild() {
        guard let d = doc else { return }
        if let s = selection, !d.nodes.indices.contains(s) { selection = nil }
        builder.rebuild(doc: d, hidden: hidden)
        builder.showHighlight(selection)
        revision += 1
        if ffd != nil { updateFFDView() }          // 自由変形中なら、作り直した後も変形と制御点を出し直す
    }

    func requestFrame(_ node: Int?) {
        frameTarget = node
        frameRequest += 1
    }

    // MARK: - 選択・表示
    func select(_ i: Int?) {
        selection = i
        guard let i = i, let d = doc else { return }
        // アウトライナで見えるよう、祖先を全部開く
        var cur = i
        var n = 0
        while let p = d.parent(of: cur), n < 1000 { expanded.insert(p); cur = p; n += 1 }
        inspectorTab = inspectorTab == .info ? .node : inspectorTab
    }

    func toggleHidden(_ i: Int) {
        if hidden.contains(i) { hidden.remove(i) } else { hidden.insert(i) }
        builder.setHidden(i, hidden.contains(i))
        revision += 1
    }

    // MARK: - ノードの編集
    func trs(_ i: Int) -> GLTFDocument.TRS { doc?.trs(i) ?? GLTFDocument.TRS() }

    /// 変換を書き換えて画面へ反映 (ドラッグ中も呼ばれるので、作り直さず速く)
    func setTRS(_ i: Int, _ v: GLTFDocument.TRS, coalescing key: String) {
        guard let d = doc else { return }
        recordUndo(coalescing: key)
        d.setTRS(i, v)
        builder.updateTransform(i, doc: d)
        if autoKey { insertKey(node: i, recordingUndo: false) }      // オートキー: 動かしたらキーを打つ
        revision += 1
    }

    func resetTransform(_ i: Int) {
        recordUndo()
        doc?.setTRS(i, GLTFDocument.TRS())
        if let d = doc { builder.updateTransform(i, doc: d) }
        revision += 1
    }

    func deleteNode(_ i: Int) {
        guard let d = doc else { return }
        recordUndo()
        if ffd?.node == i { ffd = nil; builder.showFFD(node: nil, lattice: nil, selected: nil) }
        d.detachNode(i)
        selection = nil
        rebuild()
        message = loc("削除しました: \(d.nodeName(i))")
    }

    func duplicateNode(_ i: Int) {
        guard let d = doc else { return }
        recordUndo()
        let n = d.duplicateNode(i)
        rebuild()
        if let n = n { select(n) }
    }

    func rename(_ i: Int, _ name: String) {
        recordUndo(coalescing: "rename\(i)")
        doc?.renameNode(i, name)
        revision += 1
    }

    /// メッシュのプリミティブに材質を割り当てる
    func setPrimitiveMaterial(mesh mi: Int, prim pi: Int, material: Int) {
        guard let d = doc else { return }
        recordUndo()
        var ms = d.meshes
        guard ms.indices.contains(mi) else { return }
        var prims = GLTFDocument.dicts(ms[mi]["primitives"])
        guard prims.indices.contains(pi) else { return }
        if material < 0 { prims[pi].removeValue(forKey: "material") } else { prims[pi]["material"] = material }
        ms[mi]["primitives"] = prims
        d.setArray("meshes", ms)
        rebuild()
    }

    // MARK: - 材質の編集 (JSON の階層をパスで指定)
    static func getPath(_ d: [String: Any], _ path: [String]) -> Any? {
        var cur: Any? = d
        for k in path { cur = (cur as? [String: Any])?[k] }
        return cur
    }

    private static func setPath(_ d: inout [String: Any], _ path: ArraySlice<String>, _ value: Any?) {
        guard let k = path.first else { return }
        if path.count == 1 {
            if let v = value { d[k] = v } else { d.removeValue(forKey: k) }
            return
        }
        var child = d[k] as? [String: Any] ?? [:]
        setPath(&child, path.dropFirst(), value)
        if child.isEmpty { d.removeValue(forKey: k) } else { d[k] = child }
    }

    func materialValue(_ m: Int, _ path: [String]) -> Any? {
        guard let d = doc, d.materials.indices.contains(m) else { return nil }
        return GLTFEditorState.getPath(d.materials[m], path)
    }

    /// 材質の値を書き換える。value = nil で項目を消す (glTF の既定値に戻る)
    func setMaterialValue(_ m: Int, _ path: [String], _ value: Any?, coalescing: Bool = true) {
        guard let d = doc, d.materials.indices.contains(m) else { return }
        recordUndo(coalescing: coalescing ? "mat\(m)/" + path.joined(separator: "/") : nil)
        d.updateMaterial(m) { GLTFEditorState.setPath(&$0, path[...], value) }
        // 拡張機能を使ったら extensionsUsed に登録 (仕様上の決まり)
        if path.count >= 2, path[0] == "extensions", value != nil { d.addExtensionUsed(path[1], required: false) }
        builder.applyMaterial(m, doc: d)
        revision += 1
    }

    func setMaterialTexture(_ m: Int, slot path: [String], file url: URL) {
        guard let d = doc else { return }
        do {
            recordUndo()
            let t = try d.addTexture(fromFile: url)
            d.updateMaterial(m) { GLTFEditorState.setPath(&$0, path[...], ["index": t]) }
            builder.applyMaterial(m, doc: d)
            revision += 1
            message = loc("テクスチャを設定しました: \(url.lastPathComponent)")
        } catch {
            message = loc("画像を読めません: \(error.localizedDescription)")
        }
    }

    /// 新しい材質を追加して番号を返す
    func addMaterial() -> Int? {
        guard let d = doc else { return nil }
        recordUndo()
        var ms = d.materials
        ms.append(["name": loc("新しい材質 \(ms.count)"),
                   "pbrMetallicRoughness": ["baseColorFactor": [0.8, 0.8, 0.8, 1.0], "metallicFactor": 0.0, "roughnessFactor": 0.5]])
        d.setArray("materials", ms)
        builder.applyMaterial(ms.count - 1, doc: d)
        revision += 1
        return ms.count - 1
    }

    // MARK: - アウトライナ用: 木を「深さ付きの行」に平らにする
    struct Row: Identifiable { let id: Int; let depth: Int; let hasChildren: Bool }

    func outlineRows() -> [Row] {
        guard let d = doc else { return [] }
        var rows: [Row] = []
        var seen = Set<Int>()
        func walk(_ i: Int, _ depth: Int) {
            guard !seen.contains(i), d.nodes.indices.contains(i), rows.count < 20_000 else { return }
            seen.insert(i)
            let kids = d.children(i)
            rows.append(Row(id: i, depth: depth, hasChildren: !kids.isEmpty))
            if expanded.contains(i) { for c in kids { walk(c, depth + 1) } }
        }
        for r in d.rootNodes { walk(r, 0) }
        return rows
    }

    /// 子孫を全部開く / 閉じる
    func expandAll(_ open: Bool) {
        guard let d = doc else { return }
        expanded = open ? Set(0..<d.nodes.count) : []
    }
}
