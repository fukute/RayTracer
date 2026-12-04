import AppKit
import SwiftUI
import simd

// =====================================================================
// ViewportNSView.swift
// ---------------------------------------------------------------------
// 1つのビュー(上面/正面/側面/立体)を担当する AppKit の View です。
// マウス・キーボード・右クリックメニューの処理がここにあります。
// (描画は ViewportDrawing.swift に分けてあります)
//
// 【学習ポイント】なぜ SwiftUI ではなく NSView なのか
//   SwiftUI の標準ジェスチャでは「右クリック」「中ボタンドラッグ」
//   「スクロールホイール」「修飾キー(Shift/Option)の状態」を細かく
//   扱えません。3D ツールではこれらが必須なので、NSView を継承して
//   NSEvent を直接受け取ります。SwiftUI へは NSViewRepresentable で
//   つなぎます (このファイル末尾の ViewportView)。
//
// 【操作一覧】 (Blender / Unity を参考)
//   左クリック        : 選択 / ドラッグで移動(回転・拡大は G/R/S キーで切替)
//   軸矢印をドラッグ   : その軸方向だけ移動
//   右クリック        : コンテキストメニュー (追加・複製・削除・材質編集…)
//   中ボタンドラッグ   : 視点回転(立体) / 平行移動(3面図)
//   Option+ドラッグ    : 中ボタンの代わり (トラックパッド用)
//   Shift+中ボタン     : 視点の平行移動
//   ホイール/ピンチ    : 拡大縮小   Shift+ホイール: 平行移動
//   G / R / S         : 移動 / 回転 / 拡大縮小ツール
//   W                 : ワイヤーフレーム ⇔ ソリッド
//   F                 : 選択物を画面中央へ
//   Delete            : 削除      Shift+D : 複製
// =====================================================================

/// メニューやツールバーで使う、種類の一覧 (内部名, 表示名)
enum EditorCatalog {
    static let objects: [(String, String)] = [
        ("sphere", loc("球")), ("box", loc("ボックス")), ("plane", loc("平面")),
        ("cylinder", loc("円柱")), ("cone", loc("円錐")), ("torus", loc("トーラス")),
        ("sierpinski", loc("シェルピンスキー")), ("cubeframe", loc("枠立方体")),
        ("holedcube", loc("穴あき立方体")), ("gear", loc("歯車")), ("sdf", loc("SDF (ねじれ・合成)"))
    ]
    static let lights: [(String, String)] = [
        ("point", loc("点光源")), ("directional", loc("平行光源 (太陽)")), ("spot", loc("スポットライト")),
        ("area", loc("面光源")), ("ambient", loc("環境光"))
    ]
}

/// NSMenuItem に処理(クロージャ)を持たせるための小さな入れ物
final class ActionBox: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

final class ViewportNSView: NSView {

    // MARK: - 状態
    var state: EditorState!
    /// このビュー専用のカメラ (パン・ズーム・回転の状態を保持)
    var cam: ViewCamera
    /// 直近の描画で使った要素一覧 (クリック判定にも使う)
    var items: [SceneItem] = []
    /// マウス位置のワールド座標表示 (3面図のみ)
    var mouseText = ""

    /// ドラッグの種類
    enum Drag {
        case none
        case move(axis: Vec3?)   // axis が nil なら自由移動、あれば軸拘束
        case rotate, scale
        case orbit, pan
    }
    var drag: Drag = .none
    private var dragStart = CGPoint.zero
    private var startPos = Vec3.zero
    private var startRot = Vec3.zero
    private var startScale = Vec3(1, 1, 1)
    private var undoRecorded = false

    // MARK: - 初期化
    init(kind: ViewKind) {
        cam = ViewCamera(kind: kind)
        super.init(frame: .zero)
        // 3面図は初期ズームを少し大きめに
        if kind.isOrthographic { cam.zoom = 40 }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// 座標の原点を左上にする (画面Yが下向き = 投影計算と同じ向き)
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // マウスが動くたびに mouseMoved を受け取る設定 (座標表示用)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard state != nil, let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawViewport(ctx)   // ViewportDrawing.swift
    }

    func refreshItems() {
        items = Wireframe.items(of: state.scene, at: state.currentTime)
    }

    // =================================================================
    // MARK: - 選択 (ピッキング)
    // =================================================================

    /// 画面上の点 p にある要素を探す。線分までの距離が近いものを選ぶ。
    func pick(at p: CGPoint) -> Selection? {
        refreshItems()
        var best: (sel: Selection, d: CGFloat)?
        for item in items where !item.hidden || item.kind == .object {
            var d = CGFloat.infinity
            // 光源とカメラはアイコン(位置)の近くでも反応させる
            if item.kind != .object, let a = cam.project(item.anchor, in: bounds.size) {
                d = hypot(p.x - a.x, p.y - a.y) - 4
            }
            for l in item.lines {
                guard let a = cam.project(l.a, in: bounds.size),
                      let b = cam.project(l.b, in: bounds.size) else { continue }
                d = min(d, Wireframe.distance(from: p, toSegment: a, b))
            }
            // 平面の格子は画面中に広がるので、他の物を優先するため少し不利にする
            if case .object(let i) = item.selection, state.scene.objects.indices.contains(i),
               state.scene.objects[i].type == "plane" { d += 6 }
            if d < 9, best == nil || d < best!.d { best = (item.selection, d) }
        }
        return best?.sel
    }

    // =================================================================
    // MARK: - 軸矢印 (ギズモ)
    // =================================================================

    /// 軸矢印1本の情報
    struct GizmoAxis { var axis: Vec3; var color: NSColor; var from: CGPoint; var to: CGPoint }

    /// 矢印の長さ(ワールド単位)。画面上でほぼ一定の大きさに見えるよう調整
    func gizmoLength() -> Double {
        cam.kind.isOrthographic ? 60 / cam.zoom : cam.distance * 0.18
    }

    /// 選択物の位置に出す X/Y/Z の矢印。視線方向と平行な軸(短すぎるもの)は除く。
    func gizmoAxes() -> [GizmoAxis] {
        guard state.selection != .none, state.tool == .move,
              let o = cam.project(state.position, in: bounds.size) else { return [] }
        let L = gizmoLength()
        let defs: [(Vec3, NSColor)] = [
            (Vec3(1, 0, 0), .systemRed), (Vec3(0, 1, 0), .systemGreen), (Vec3(0, 0, 1), .systemBlue)
        ]
        return defs.compactMap { axis, color in
            guard let t = cam.project(state.position + axis * L, in: bounds.size),
                  hypot(t.x - o.x, t.y - o.y) > 8 else { return nil }
            return GizmoAxis(axis: axis, color: color, from: o, to: t)
        }
    }

    private func gizmoHit(at p: CGPoint) -> Vec3? {
        var best: (Vec3, CGFloat)?
        for g in gizmoAxes() {
            let d = Wireframe.distance(from: p, toSegment: g.from, g.to)
            if d < 8, best == nil || d < best!.1 { best = (g.axis, d) }
        }
        return best?.0
    }

    // =================================================================
    // MARK: - 左ボタン: 選択とドラッグ
    // =================================================================

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        dragStart = p
        undoRecorded = false
        let mods = event.modifierFlags

        // Option+ドラッグ = 視点操作 (中ボタンの代用)
        if mods.contains(.option) {
            drag = (mods.contains(.shift) || cam.kind.isOrthographic) ? .pan : .orbit
            return
        }
        // 矢印の上で押したら軸拘束移動
        if let axis = gizmoHit(at: p) {
            beginTransform(.move(axis: axis)); return
        }
        // それ以外は選択
        if let sel = pick(at: p) {
            state.selection = sel
            switch state.tool {
            case .move:   beginTransform(.move(axis: nil))
            case .rotate: beginTransform(.rotate)
            case .scale:  beginTransform(.scale)
            }
        } else {
            state.selection = .none
            drag = .none
        }
        needsDisplay = true
    }

    /// ドラッグ開始時の値を覚える (以降は「開始値 + 総移動量」で計算 → 誤差が溜まらない)
    private func beginTransform(_ mode: Drag) {
        // 回転・拡大はオブジェクトだけ対象
        if case .object = state.selection {} else {
            if case .move = mode {} else { drag = .none; return }
        }
        startPos = state.position
        startRot = state.rotation
        startScale = state.scale
        drag = mode
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let dx = Double(p.x - dragStart.x), dy = Double(p.y - dragStart.y)
        let size = bounds.size

        switch drag {
        case .none: return

        case .orbit:
            cam.orbit(dx: Double(event.deltaX), dy: Double(event.deltaY))
        case .pan:
            cam.pan(dx: Double(event.deltaX), dy: Double(event.deltaY), in: size)

        case .move(let axis):
            ensureUndo()
            var delta = Vec3.zero
            if let axis = axis {
                // 軸拘束: マウス移動を「その軸の画面上の向き」に射影して移動量にする
                if let s0 = cam.project(startPos, in: size),
                   let s1 = cam.project(startPos + axis, in: size) {
                    let sx = Double(s1.x - s0.x), sy = Double(s1.y - s0.y)
                    let len2 = sx * sx + sy * sy
                    if len2 > 1e-9 { delta = axis * ((dx * sx + dy * sy) / len2) }
                }
            } else if cam.kind.isOrthographic {
                // 3面図: 画面の面内で移動
                delta = cam.worldDelta(dx: dx, dy: dy, at: startPos, in: size)
            } else if event.modifierFlags.contains(.shift) {
                // 立体図 + Shift: 上下(Y)だけ移動
                delta = Vec3(0, cam.worldDelta(dx: 0, dy: dy, at: startPos, in: size).y, 0)
            } else if let g0 = cam.groundPoint(at: dragStart, in: size, planeY: startPos.y),
                      let g1 = cam.groundPoint(at: p, in: size, planeY: startPos.y) {
                // 立体図: 物体と同じ高さの水平面の上を動かす
                delta = g1 - g0
            }
            state.position = startPos + state.snapped(delta)

        case .rotate:
            ensureUndo()
            var r = startRot
            let angle = dx * 0.5                         // 1ピクセル = 0.5度
            switch cam.kind {                            // 見ている方向の軸まわりに回す
            case .front: r.z += angle
            case .right: r.x += angle
            default:     r.y += angle
            }
            if state.snapEnabled {                       // スナップ時は15度刻み
                r = Vec3((r.x / 15).rounded() * 15, (r.y / 15).rounded() * 15, (r.z / 15).rounded() * 15)
            }
            state.rotation = r

        case .scale:
            ensureUndo()
            state.scale = startScale * exp(dx * 0.01)    // 右へ=拡大, 左へ=縮小 (一様)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) { drag = .none }

    /// 実際に値を変える直前に1回だけ Undo 履歴へ保存 (クリックだけなら保存しない)
    private func ensureUndo() {
        if !undoRecorded { state.recordUndo(); undoRecorded = true }
    }

    // =================================================================
    // MARK: - 中ボタン / ホイール / ピンチ / マウス移動
    // =================================================================

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    override func otherMouseDragged(with event: NSEvent) {
        let pan = event.modifierFlags.contains(.shift) || cam.kind.isOrthographic
        if pan { cam.pan(dx: Double(event.deltaX), dy: Double(event.deltaY), in: bounds.size) }
        else   { cam.orbit(dx: Double(event.deltaX), dy: Double(event.deltaY)) }
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.shift) {
            cam.pan(dx: Double(event.scrollingDeltaX), dy: Double(event.scrollingDeltaY), in: bounds.size)
        } else {
            let k = event.hasPreciseScrollingDeltas ? 0.01 : 0.05   // トラックパッドは細かい
            cam.zoomBy(exp(Double(event.scrollingDeltaY) * k))
        }
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        cam.zoomBy(1 + Double(event.magnification))
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        guard cam.kind.isOrthographic else { return }
        let p = convert(event.locationInWindow, from: nil)
        let w = worldPoint(at: p)
        let (r, u, _) = cam.axes
        mouseText = String(format: "%@: %.2f   %@: %.2f",
                           axisName(r), w.dot(r), axisName(u), w.dot(u))
        needsDisplay = true
    }

    /// ベクトルが向いている軸の名前 ("X", "-Z" など)
    private func axisName(_ v: Vec3) -> String {
        let names = ["X", "Y", "Z"]
        let i = (0..<3).max { abs(v[$0]) < abs(v[$1]) }!
        return (v[i] < 0 ? "-" : "") + names[i]
    }

    /// 画面上の点に対応するワールド座標 (追加メニューで使う)
    /// 3面図: 画面の面内の点 / 立体図: 地面(y=0)との交点
    func worldPoint(at p: CGPoint) -> Vec3 {
        if cam.kind.isOrthographic {
            let ray = cam.ray(at: p, in: bounds.size)
            // 視線方向の成分は注視点と同じにする (平面上の点にする)
            let f = cam.axes.f
            return ray.origin - f * ray.origin.dot(f) + f * cam.center.dot(f)
        }
        return cam.groundPoint(at: p, in: bounds.size, planeY: 0) ?? .zero
    }

    // =================================================================
    // MARK: - キーボード
    // =================================================================

    override func keyDown(with event: NSEvent) {
        // Delete(51) / Forward Delete(117)
        if event.keyCode == 51 || event.keyCode == 117 { state.deleteSelected(); needsDisplay = true; return }
        guard let ch = event.charactersIgnoringModifiers?.lowercased() else { return }
        switch ch {
        case "g": state.tool = .move
        case "r": state.tool = .rotate
        case "s": state.tool = .scale
        case "w": state.shadeMode = state.shadeMode == .wireframe ? .solid : .wireframe
        case "f": cam.center = state.position            // 選択物を中央へ
        case "i": state.insertKeyframe()                 // キー挿入
        case " ": state.togglePlay()                     // 再生 / 停止
        case "d" where event.modifierFlags.contains(.shift): state.duplicateSelected()
        default: super.keyDown(with: event); return
        }
        needsDisplay = true
    }

    // =================================================================
    // MARK: - 右クリックメニュー
    // =================================================================

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        // 右クリックした物を選択 (Blender と同じ挙動)。何も無ければ選択はそのまま
        if let sel = pick(at: p) { state.selection = sel }
        needsDisplay = true
        NSMenu.popUpContextMenu(buildMenu(at: p), with: event, for: self)
    }

    private func menuItem(_ title: String, _ action: @escaping () -> Void) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
        mi.target = self
        mi.representedObject = ActionBox(action)
        return mi
    }

    @objc private func runMenuAction(_ sender: NSMenuItem) {
        (sender.representedObject as? ActionBox)?.run()
        needsDisplay = true
    }

    private func buildMenu(at p: CGPoint) -> NSMenu {
        let menu = NSMenu()
        let at = state.snapped(worldPoint(at: p))

        // --- 選択中の要素に対する操作 ---
        if state.selection != .none {
            let title: String
            switch state.selection {
            case .object(let i) where state.scene.objects.indices.contains(i):
                title = state.scene.objects[i].name ?? state.scene.objects[i].type
            case .light(let i) where state.scene.lights.indices.contains(i):
                title = loc("光源: ") + state.scene.lights[i].type
            case .object, .light: title = loc("(削除済み)")
            default:             title = loc("カメラ")
            }
            let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            menu.addItem(menuItem(loc("プロパティを編集…")) { [state] in state!.inspectorTab = .object })
            if case .object = state.selection {
                menu.addItem(menuItem(loc("色・テクスチャ・材質を編集…")) { [state] in state!.inspectorTab = .material })
            }
            menu.addItem(menuItem(loc("キーフレームを挿入 (現在時刻)")) { [state] in state!.insertKeyframe() })
            if state.selection != .camera {
                menu.addItem(menuItem(loc("複製")) { [state] in state!.duplicateSelected() })
                menu.addItem(menuItem(loc("削除")) { [state] in state!.deleteSelected() })
            }
            if case .object(let i) = state.selection, state.scene.objects.indices.contains(i) {
                let hidden = state.scene.objects[i].visible == false
                menu.addItem(menuItem(hidden ? loc("表示する") : loc("非表示にする")) { [state] in
                    guard let st = state, st.scene.objects.indices.contains(i) else { return }
                    st.recordUndo()
                    st.scene.objects[i].visible = hidden
                })
            }
            menu.addItem(.separator())
        }

        // --- 追加メニュー (クリックした位置に置く) ---
        let addObj = NSMenuItem(title: loc("オブジェクトを追加"), action: nil, keyEquivalent: "")
        let objSub = NSMenu()
        for (type, name) in EditorCatalog.objects {
            objSub.addItem(menuItem(name) { [state] in state!.addObject(type: type, at: at) })
        }
        addObj.submenu = objSub
        menu.addItem(addObj)

        let addLit = NSMenuItem(title: loc("光源を追加"), action: nil, keyEquivalent: "")
        let litSub = NSMenu()
        for (type, name) in EditorCatalog.lights {
            litSub.addItem(menuItem(name) { [state] in state!.addLight(type: type, at: at) })
        }
        addLit.submenu = litSub
        menu.addItem(addLit)

        // --- ビューに関する操作 ---
        menu.addItem(.separator())
        if cam.kind == .perspective {
            menu.addItem(menuItem(loc("この視点をレンダリングカメラに設定")) { [weak self] in
                guard let self = self else { return }
                self.state.alignCamera(position: self.cam.eye, target: self.cam.center)
            })
        }
        menu.addItem(menuItem(loc("ビューを初期位置に戻す")) { [weak self] in
            guard let self = self else { return }
            self.cam = ViewCamera(kind: self.cam.kind)
            if self.cam.kind.isOrthographic { self.cam.zoom = 40 }
        })
        return menu
    }
}

// =====================================================================
// SwiftUI との橋渡し
// =====================================================================

/// SwiftUI から ViewportNSView を使うためのラッパー。
/// state が変わるたびに updateNSView が呼ばれ、再描画を依頼する。
struct ViewportView: NSViewRepresentable {
    @ObservedObject var state: EditorState
    let kind: ViewKind

    func makeNSView(context: Context) -> ViewportNSView {
        let v = ViewportNSView(kind: kind)
        v.state = state
        return v
    }

    func updateNSView(_ nsView: ViewportNSView, context: Context) {
        nsView.state = state
        nsView.needsDisplay = true
    }
}
