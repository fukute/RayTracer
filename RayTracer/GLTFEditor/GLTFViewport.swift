import SwiftUI
import SceneKit
import AppKit
import simd

// =====================================================================
// GLTFViewport.swift  — glTF エディタの 3D ビュー (上面 / 正面 / 側面 / 立体)
// ---------------------------------------------------------------------
// 操作はシーンエディタと同じです:
//   左クリック            … 選択 (何も無い所で選択解除)
//   左ドラッグ (物の上)   … 選択中ツールで 移動 / 回転 / 拡大縮小
//                            立体ビューの移動は床に平行。Shift を押すと上下に動かす
//   左ドラッグ (何も無い所) / 中ボタン / Option+ドラッグ … 立体=視点回転 / 3面図=平行移動
//   Shift+Option ドラッグ … 平行移動
//   ホイール / ピンチ      … ズーム (Shift+ホイールで平行移動)
//   右クリック            … メニュー (フォーカス・複製・削除・非表示・材質)
//   G / R / S … ツール切替   W … ワイヤーフレーム   F … フォーカス
//   Delete … 削除   Shift+D … 複製   H … 非表示
//
// 【学習ポイント】マウス位置 → 3D の位置
//   unprojectPoint で画面の点を「手前 (z=0)」と「奥 (z=1)」の 2 点に戻すと、
//   その 2 点を結ぶ線がマウスの下を通るレイになる。
//   そのレイと「動かす平面」の交点を、ドラッグ開始時と今とで比べれば、移動量が分かる。
// =====================================================================

final class GLTFSceneView: SCNView {
    var kind: ViewKind = .perspective
    weak var state: GLTFEditorState?
    let cameraNode = SCNNode()
    var lastFrameRequest = -1
    var lastLookRequest = 0

    // カメラ
    private var target = SIMD3<Float>(0, 0, 0)
    private var distance: Float = 5
    private var yaw: Float = 0.7
    private var pitch: Float = 0.45
    private var orthoScale: Float = 2
    private var radius: Float = 1

    // ドラッグ
    private enum Drag { case none, orbit, pan, move, rotate, scale, ffdPoint }
    private var drag: Drag = .none
    private var downPoint = CGPoint.zero
    private var lastPoint = CGPoint.zero
    private var dragNode: Int?
    private var startTRS = GLTFDocument.TRS()
    private var planePoint = SIMD3<Float>(0, 0, 0)
    private var planeNormal = SIMD3<Float>(0, 1, 0)
    private var startHit = SIMD3<Float>(0, 0, 0)
    private var parentInverse = matrix_identity_float4x4
    // 自由変形の制御点ドラッグ用
    private var ffdIndex = 0
    private var ffdStartLocal = SIMD3<Float>(0, 0, 0)
    private var nodeInverse = matrix_identity_float4x4

    func attach(state: GLTFEditorState, kind: ViewKind) {
        self.state = state
        self.kind = kind
        scene = state.builder.scene
        let cam = SCNCamera()
        cam.usesOrthographicProjection = kind.isOrthographic
        cam.fieldOfView = 40
        cameraNode.camera = cam
        cameraNode.name = "editorCamera"
        scene?.rootNode.addChildNode(cameraNode)
        pointOfView = cameraNode
        allowsCameraControl = false
        autoenablesDefaultLighting = false
        antialiasingMode = .multisampling4X
        backgroundColor = kind.isOrthographic ? NSColor(white: 0.20, alpha: 1) : NSColor(white: 0.24, alpha: 1)
        if kind == .top { pitch = .pi / 2 }
        updateCamera()
    }

    override var acceptsFirstResponder: Bool { true }

    // MARK: - カメラ
    func frameCamera(on node: Int?) {
        guard let st = state else { return }
        var lo = st.builder.modelBounds.min, hi = st.builder.modelBounds.max
        if let n = node, let sn = st.builder.nodeMap[n] {
            // ノードの範囲をワールド座標で求める (8 隅を変換)
            let (a, b) = sn.boundingBox
            if a.x <= b.x {
                var l = SIMD3<Float>(repeating: .infinity), h = SIMD3<Float>(repeating: -.infinity)
                for k in 0..<8 {
                    let p = SIMD3<Float>(Float((k & 1) == 0 ? a.x : b.x), Float((k & 2) == 0 ? a.y : b.y), Float((k & 4) == 0 ? a.z : b.z))
                    let w = sn.simdConvertPosition(p, to: nil)
                    l = pointwiseMin(l, w); h = pointwiseMax(h, w)
                }
                lo = l; hi = h
            }
        }
        target = (lo + hi) * 0.5
        radius = max(simd_length(hi - lo) * 0.5, 1e-4)
        distance = radius * 2.8
        orthoScale = radius * 1.15
        if kind == .perspective { cameraNode.camera?.fieldOfView = 40 }
        updateCamera()
    }

    func updateCamera() {
        guard let cam = cameraNode.camera else { return }
        let far = max(distance, radius * 20)
        cam.zNear = Double(max(radius * 0.002, 1e-5))
        cam.zFar = Double(far * 50)
        cam.orthographicScale = Double(orthoScale)
        var dir: SIMD3<Float>
        var up = SIMD3<Float>(0, 1, 0)
        switch kind {
        case .perspective:
            dir = SIMD3(cos(pitch) * sin(yaw), sin(pitch), cos(pitch) * cos(yaw))
        case .top:
            dir = SIMD3(0, 1, 0); up = SIMD3(0, 0, -1)
        case .front:
            dir = SIMD3(0, 0, 1)
        case .right:
            dir = SIMD3(1, 0, 0)
        }
        // 平行投影は物に食い込まないよう十分遠くに置く (見え方は orthographicScale で決まる)
        let d = kind.isOrthographic ? far : distance
        cameraNode.simdPosition = target + dir * d
        cameraNode.simdLook(at: target, up: up, localFront: SIMD3(0, 0, -1))
        // 立体ビューの視点を状態に知らせておく (「今の視点にカメラを追加」で使う)
        if kind == .perspective, let st = state {
            let e = target + dir * d
            st.perspectiveEye = SIMD3<Double>(Double(e.x), Double(e.y), Double(e.z))
            st.perspectiveTarget = SIMD3<Double>(Double(target.x), Double(target.y), Double(target.z))
            st.perspectiveFov = Double(cam.fieldOfView)
        }
    }

    // MARK: - マウス位置からレイ・平面との交点
    private func ray(_ p: CGPoint) -> (o: SIMD3<Float>, d: SIMD3<Float>) {
        let a = unprojectPoint(SCNVector3(Float(p.x), Float(p.y), 0))
        let b = unprojectPoint(SCNVector3(Float(p.x), Float(p.y), 1))
        let o = SIMD3<Float>(Float(a.x), Float(a.y), Float(a.z))
        let e = SIMD3<Float>(Float(b.x), Float(b.y), Float(b.z))
        return (o, simd_normalize(e - o))
    }

    private func planeHit(_ p: CGPoint) -> SIMD3<Float>? {
        let r = ray(p)
        let denom = simd_dot(r.d, planeNormal)
        guard abs(denom) > 1e-6 else { return nil }
        let t = simd_dot(planePoint - r.o, planeNormal) / denom
        return r.o + r.d * t
    }

    private func pick(_ p: CGPoint) -> Int? {
        let opts: [SCNHitTestOption: Any] = [
            .categoryBitMask: GLTFSceneBuilder.modelMask,
            .searchMode: SCNHitTestSearchMode.closest.rawValue,
            .ignoreHiddenNodes: true,
        ]
        guard let hit = hitTest(p, options: opts).first else { return nil }
        return GLTFSceneBuilder.gltfIndex(of: hit.node)
    }

    private func pickFFD(_ p: CGPoint) -> Int? {
        let opts: [SCNHitTestOption: Any] = [
            .categoryBitMask: GLTFSceneBuilder.ffdMask,
            .searchMode: SCNHitTestSearchMode.closest.rawValue,
            .ignoreHiddenNodes: false,
        ]
        guard let hit = hitTest(p, options: opts).first else { return nil }
        return GLTFSceneBuilder.ffdIndex(of: hit.node)
    }

    /// 制御点のドラッグ開始: 動かす面を決め、ノードのローカル座標へ戻す行列を覚える
    private func beginPointDrag(_ k: Int, at p: CGPoint, vertical: Bool) {
        guard let st = state, let f = st.ffd, let sn = st.builder.nodeMap[f.node], let local = st.ffdPoint(k) else {
            drag = .none; return
        }
        ffdIndex = k
        ffdStartLocal = local
        nodeInverse = simd_inverse(sn.simdWorldTransform)
        planePoint = sn.simdConvertPosition(local, to: nil)
        let front = cameraNode.simdWorldFront
        if kind.isOrthographic {
            planeNormal = front
        } else if vertical {
            let h = SIMD3<Float>(front.x, 0, front.z)
            planeNormal = simd_length(h) > 1e-4 ? simd_normalize(h) : SIMD3(0, 0, 1)
        } else {
            planeNormal = SIMD3(0, 1, 0)
        }
        startHit = planeHit(p) ?? planePoint
        drag = .ffdPoint
    }

    // MARK: - マウス操作
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        downPoint = p; lastPoint = p
        let flags = event.modifierFlags
        if flags.contains(.option) {
            drag = (flags.contains(.shift) || kind.isOrthographic) ? .pan : .orbit
            return
        }
        // 自由変形中: 制御点をつかむ。それ以外の場所は視点操作だけ (選択は変えない)
        if let st = state, st.ffd != nil {
            if let k = pickFFD(p) {
                st.selectFFDPoint(k)
                beginPointDrag(k, at: p, vertical: flags.contains(.shift))
            } else {
                drag = kind.isOrthographic ? .pan : .orbit
            }
            return
        }
        guard let st = state, let idx = pick(p) else {
            state?.select(nil)
            drag = kind.isOrthographic ? .pan : .orbit
            return
        }
        st.select(idx)
        beginNodeDrag(idx, at: p, vertical: flags.contains(.shift))
    }

    private func beginNodeDrag(_ idx: Int, at p: CGPoint, vertical: Bool) {
        guard let st = state, let sn = st.builder.nodeMap[idx] else { drag = .none; return }
        dragNode = idx
        startTRS = st.trs(idx)
        parentInverse = simd_inverse(sn.parent?.simdWorldTransform ?? matrix_identity_float4x4)
        let front = cameraNode.simdWorldFront
        planePoint = sn.simdWorldPosition
        if kind.isOrthographic {
            planeNormal = front                                     // 画面に平行な面
        } else if vertical {
            let h = SIMD3<Float>(front.x, 0, front.z)               // 立てた面 (上下に動かす)
            planeNormal = simd_length(h) > 1e-4 ? simd_normalize(h) : SIMD3(0, 0, 1)
        } else {
            planeNormal = SIMD3(0, 1, 0)                            // 床に平行な面
        }
        startHit = planeHit(p) ?? planePoint
        switch st.tool {
        case .move: drag = .move
        case .rotate: drag = .rotate
        case .scale: drag = .scale
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let dx = Float(p.x - lastPoint.x), dy = Float(p.y - lastPoint.y)
        let totalX = Float(p.x - downPoint.x)
        lastPoint = p
        guard let st = state else { return }
        switch drag {
        case .orbit:
            yaw -= dx * 0.01
            pitch = min(1.55, max(-1.55, pitch - dy * 0.01))
            updateCamera()
        case .pan:
            panBy(dx: dx, dy: dy)
        case .move:
            guard let i = dragNode, let cur = planeHit(p) else { return }
            let deltaWorld = cur - startHit
            let local = parentInverse * SIMD4<Float>(deltaWorld.x, deltaWorld.y, deltaWorld.z, 0)
            var v = startTRS
            v.t = startTRS.t + SIMD3<Double>(Double(local.x), Double(local.y), Double(local.z))
            st.setTRS(i, v, coalescing: "drag\(i)")
        case .rotate:
            guard let i = dragNode else { return }
            // 回転軸: 3面図は視線方向、立体は上下軸。親の座標系に直してから掛ける
            let axisWorld: SIMD3<Float> = kind.isOrthographic ? -cameraNode.simdWorldFront : SIMD3(0, 1, 0)
            let a4 = parentInverse * SIMD4<Float>(axisWorld.x, axisWorld.y, axisWorld.z, 0)
            var axis = SIMD3<Double>(Double(a4.x), Double(a4.y), Double(a4.z))
            axis = simd_length(axis) > 1e-9 ? simd_normalize(axis) : SIMD3(0, 1, 0)
            let angle = Double(totalX) * 0.01
            var v = startTRS
            v.r = (simd_quatd(angle: angle, axis: axis) * startTRS.r).normalized
            st.setTRS(i, v, coalescing: "drag\(i)")
        case .scale:
            guard let i = dragNode else { return }
            var v = startTRS
            v.s = startTRS.s * Double(exp(totalX * 0.01))
            st.setTRS(i, v, coalescing: "drag\(i)")
        case .ffdPoint:
            guard let cur = planeHit(p) else { return }
            let a = nodeInverse * SIMD4<Float>(startHit.x, startHit.y, startHit.z, 1)
            let b = nodeInverse * SIMD4<Float>(cur.x, cur.y, cur.z, 1)
            let delta = SIMD3<Float>(b.x - a.x, b.y - a.y, b.z - a.z)
            st.moveFFDPoint(ffdIndex, to: ffdStartLocal + delta)
        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        drag = .none
        dragNode = nil
    }

    // 中ボタン: 視点回転 (Shift で平行移動)
    override func otherMouseDown(with event: NSEvent) {
        lastPoint = convert(event.locationInWindow, from: nil)
        drag = (event.modifierFlags.contains(.shift) || kind.isOrthographic) ? .pan : .orbit
    }
    override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func otherMouseUp(with event: NSEvent) { drag = .none }

    private func panBy(dx: Float, dy: Float) {
        // 1 ピクセルあたりの移動量: 平行投影は orthographicScale (画面の高さの半分) から求める
        let h = Float(max(bounds.height, 1))
        let worldPerPixel = kind.isOrthographic ? orthoScale * 2 / h : distance * 0.8 / h
        let right = cameraNode.simdWorldRight, up = cameraNode.simdWorldUp
        target -= (right * dx + up * dy) * worldPerPixel
        updateCamera()
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 1 : 10)
        if event.modifierFlags.contains(.shift) {
            panBy(dx: Float(event.scrollingDeltaX) * -1, dy: dy)
            return
        }
        zoom(by: exp(-dy * 0.01))
    }

    override func magnify(with event: NSEvent) { zoom(by: Float(1 - event.magnification)) }

    private func zoom(by f: Float) {
        let k = min(max(f, 0.2), 5)
        if kind == .perspective {
            let minDist = max(radius * 0.05, 1e-3)
            let newDist = distance * k
            if newDist < minDist {
                // 注視点に近づきすぎたら、注視点ごと前へ進む (Blender のように止まらずに寄れる)
                let forward = cameraNode.simdWorldFront
                target += forward * (minDist - newDist + distance * (1 - k))
                distance = minDist
            } else {
                distance = newDist
            }
        } else {
            orthoScale = max(radius * 1e-4, orthoScale * k)
        }
        updateCamera()
    }

    /// 指定の視点 (glTF のカメラ) から見る
    func look(eye: SIMD3<Double>, target t: SIMD3<Double>, fov: Double) {
        guard kind == .perspective else { return }
        let e = SIMD3<Float>(Float(eye.x), Float(eye.y), Float(eye.z))
        target = SIMD3<Float>(Float(t.x), Float(t.y), Float(t.z))
        let v = e - target
        distance = max(simd_length(v), 1e-3)
        yaw = atan2(v.x, v.z)
        pitch = asin(max(-1, min(1, v.y / distance)))
        cameraNode.camera?.fieldOfView = CGFloat(fov)
        updateCamera()
    }

    // MARK: - キー
    override func keyDown(with event: NSEvent) {
        guard let st = state else { return }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if event.keyCode == 51 || event.keyCode == 117 {           // Delete / Forward Delete
            if let s = st.selection { st.deleteNode(s) }
            return
        }
        switch key {
        case "g": st.tool = .move
        case "r": st.tool = .rotate
        case "s": st.tool = .scale
        case "w": st.wireframe.toggle()
        case "f": st.requestFrame(st.selection)
        case "h": if let s = st.selection { st.toggleHidden(s) }
        case "i": if let s = st.selection { st.insertKey(node: s) }      // キー挿入
        case " ": st.togglePlay()                                          // 再生 / 停止
        case "d" where event.modifierFlags.contains(.shift):
            if let s = st.selection { st.duplicateNode(s) }
        default: super.keyDown(with: event)
        }
    }

    // MARK: - 右クリックメニュー
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let st = state else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        if st.ffd == nil, let idx = pick(p) { st.select(idx) }
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, _ enabled: Bool = true) {
            let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
            it.target = self
            it.isEnabled = enabled
            menu.addItem(it)
        }
        menu.autoenablesItems = false
        let has = st.selection != nil
        if let s = st.selection, let d = st.doc {
            let title = NSMenuItem(title: d.nodeName(s), action: nil, keyEquivalent: "")
            title.isEnabled = false
            menu.addItem(title)
            menu.addItem(.separator())
        }
        item(loc("選択物にフォーカス (F)"), #selector(menuFocus), has)
        item(loc("材質を編集"), #selector(menuMaterial), has)
        item(loc("位置・回転・拡大をリセット"), #selector(menuReset), has)
        if st.ffd == nil {
            let hasMesh = st.selection.flatMap { s in st.doc.flatMap { GLTFDocument.int($0.node(s)["mesh"]) } } != nil
            item(loc("自由変形を開始"), #selector(menuFFD), hasMesh)
        } else {
            item(loc("自由変形を適用"), #selector(menuFFDApply))
            item(loc("自由変形を取り消す"), #selector(menuFFDCancel))
        }
        menu.addItem(.separator())
        item(loc("複製 (Shift+D)"), #selector(menuDuplicate), has)
        item(has && st.hidden.contains(st.selection!) ? loc("表示する (H)") : loc("非表示にする (H)"), #selector(menuHide), has)
        item(loc("削除 (Delete)"), #selector(menuDelete), has)
        menu.addItem(.separator())
        item(loc("全体を表示"), #selector(menuFrameAll))
        item(st.wireframe ? loc("ソリッド表示 (W)") : loc("ワイヤーフレーム表示 (W)"), #selector(menuWire))
        return menu
    }

    @objc private func menuFocus() { state?.requestFrame(state?.selection) }
    @objc private func menuFFD() { state?.beginFFD(); state?.inspectorTab = .node }
    @objc private func menuFFDApply() { state?.endFFD(apply: true) }
    @objc private func menuFFDCancel() { state?.endFFD(apply: false) }
    @objc private func menuMaterial() {
        guard let st = state, let s = st.selection, let d = st.doc,
              let mi = GLTFDocument.int(d.node(s)["mesh"]),
              let first = GLTFDocument.dicts(d.meshes[mi]["primitives"]).first,
              let m = GLTFDocument.int(first["material"]) else { state?.inspectorTab = .material; return }
        st.selectedMaterial = m
        st.inspectorTab = .material
    }
    @objc private func menuReset() { if let s = state?.selection { state?.resetTransform(s) } }
    @objc private func menuDuplicate() { if let s = state?.selection { state?.duplicateNode(s) } }
    @objc private func menuHide() { if let s = state?.selection { state?.toggleHidden(s) } }
    @objc private func menuDelete() { if let s = state?.selection { state?.deleteNode(s) } }
    @objc private func menuFrameAll() { state?.requestFrame(nil) }
    @objc private func menuWire() { state?.wireframe.toggle() }
}

// MARK: - SwiftUI から使うための包み
struct GLTFViewport: NSViewRepresentable {
    @ObservedObject var state: GLTFEditorState
    let kind: ViewKind

    func makeNSView(context: Context) -> GLTFSceneView {
        let v = GLTFSceneView(frame: .zero, options: nil)
        v.attach(state: state, kind: kind)
        return v
    }

    func updateNSView(_ v: GLTFSceneView, context: Context) {
        v.debugOptions = state.wireframe ? [.renderAsWireframe] : []
        if v.lastLookRequest != state.lookRequest, let pose = state.lookPose {
            v.lastLookRequest = state.lookRequest
            v.look(eye: pose.eye, target: pose.target, fov: pose.fov)
        }
        if v.lastFrameRequest != state.frameRequest {
            v.lastFrameRequest = state.frameRequest
            v.frameCamera(on: state.frameTarget)
        }
    }
}
