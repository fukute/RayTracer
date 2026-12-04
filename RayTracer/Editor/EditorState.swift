import Foundation
import SwiftUI
import simd

// =====================================================================
// EditorState.swift
// ---------------------------------------------------------------------
// シーンエディタ全体の「状態」を1か所で管理するクラスです。
//
// 【学習ポイント】MVVM 風の構成
//   Model     : SceneFile (JSON と 1:1 に対応する Codable な struct)
//   ViewModel : EditorState (このファイル。SwiftUI から監視される)
//   View      : ViewportView / Inspector / Timeline など
//
// SceneFile は「値型 (struct)」なので、代入するとコピーが作られます。
// これを利用して Undo/Redo を「編集前のコピーを積むだけ」で実現しています。
// (Blender や Unity の Undo も、考え方としてはこれと近いものです)
// =====================================================================

/// 現在選択されているものを表す列挙型。
/// 配列のインデックスで管理するので、削除時は選択を解除して安全にします。
enum Selection: Equatable {
    case none
    case object(Int)   // objects[index]
    case light(Int)    // lights[index]
    case camera        // カメラ(1つだけ)
}

/// 3D ビューでのマウスドラッグの動作モード (Blender の G/R/S キーに相当)
enum ToolMode: String, CaseIterable {
    case move   = "移動"
    case rotate = "回転"
    case scale  = "拡大縮小"

    var icon: String {
        switch self {
        case .move:   return "arrow.up.and.down.and.arrow.left.and.right"
        case .rotate: return "arrow.triangle.2.circlepath"
        case .scale:  return "arrow.up.left.and.arrow.down.right"
        }
    }
}

/// インスペクタのタブ
enum InspectorTab: String, CaseIterable {
    case object   = "オブジェクト"
    case material = "材質"
    case scene    = "シーン"
}

/// 表示モード (ワイヤーフレーム / ソリッド)
enum ShadeMode: String, CaseIterable {
    case wireframe = "ワイヤーフレーム"
    case solid     = "ソリッド"
}

// ---------------------------------------------------------------------
// Vec3 <-> [Double] の変換ヘルパー
// JSON モデルは [Double] で座標を持つため、編集時は Vec3 に変換して扱います。
// ---------------------------------------------------------------------
func arr(_ v: Vec3) -> [Double] { [v.x, v.y, v.z] }
func vec(_ a: [Double]?, default d: Vec3 = .zero) -> Vec3 {
    guard let a = a, a.count >= 3 else { return d }
    return Vec3(a[0], a[1], a[2])
}

@MainActor
final class EditorState: ObservableObject {

    // MARK: - 公開プロパティ (SwiftUI が変更を監視する)

    /// 編集中のシーン本体。変更されると画面が自動で再描画される。
    @Published var scene: SceneFile
    /// 現在の選択
    @Published var selection: Selection = .none
    /// インスペクタ(右パネル)で開いているタブ。右クリックメニューからも切り替える。
    @Published var inspectorTab: InspectorTab = .object
    /// ドラッグ操作の種類
    @Published var tool: ToolMode = .move
    /// 表示モード
    @Published var shadeMode: ShadeMode = .wireframe
    /// グリッドにスナップするか (Blender の Snap)
    @Published var snapEnabled = false
    @Published var snapStep: Double = 0.5
    /// タイムラインの現在時刻 (秒)
    @Published var currentTime: Double = 0
    /// アニメーション再生中か (処理は AnimationEditing.swift の togglePlay)
    @Published var isPlaying = false
    /// タイムラインで時刻・キーをフレーム単位にそろえるか
    @Published var snapToFrame = true
    var playTimer: Timer?
    /// 編集済みで未保存か
    @Published var isDirty = false
    /// 元のファイル位置 (テクスチャの相対パス解決に使う)
    var fileURL: URL?

    // MARK: - Undo / Redo
    // 編集の「直前」のシーンを undoStack に積み、戻すときは逆に積み替えます。
    private var undoStack: [SceneFile] = []
    private var redoStack: [SceneFile] = []
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    // MARK: - 初期化

    init(scene: SceneFile = SampleSceneGenerator.generate()) {
        self.scene = scene
    }

    // =================================================================
    // MARK: - Undo / Redo
    // =================================================================

    /// 変更を加える「前」に必ず呼ぶ。現在の状態を履歴へ保存する。
    /// ドラッグ中は毎フレーム呼ぶと履歴が膨らむので、開始時に1回だけ呼ぶこと。
    func recordUndo() {
        lastCoalesceKey = nil           // 明示的な記録は、まとめ処理を打ち切る
        undoStack.append(scene)
        if undoStack.count > 100 { undoStack.removeFirst() }  // 上限100件
        redoStack.removeAll()                                  // 新しい編集でやり直しは無効
        isDirty = true
    }

    // 連続編集をまとめるための記録 (recordUndo(coalescing:) 用)
    private var lastCoalesceKey: String?
    private var lastCoalesceTime = Date.distantPast

    /// 同じ項目 (key) を短時間に続けて編集する場合は、Undo 履歴を1件にまとめる。
    /// スライダーやカラーピッカーのドラッグ中に、履歴が大量に積まれるのを防ぐ。
    func recordUndo(coalescing key: String) {
        let now = Date()
        if key == lastCoalesceKey, now.timeIntervalSince(lastCoalesceTime) < 0.6 {
            lastCoalesceTime = now      // 連続中は時刻だけ更新して、履歴は増やさない
            isDirty = true
            return
        }
        recordUndo()
        lastCoalesceKey = key
        lastCoalesceTime = now
    }

    func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(scene)
        scene = prev
        validateSelection()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(scene)
        scene = next
        validateSelection()
    }

    /// 削除や Undo の後、選択が範囲外を指していたら解除する
    private func validateSelection() {
        switch selection {
        case .object(let i) where i >= scene.objects.count: selection = .none
        case .light(let i)  where i >= scene.lights.count:  selection = .none
        default: break
        }
    }

    // =================================================================
    // MARK: - オブジェクトの追加・削除・複製
    // =================================================================

    /// 指定した種類のオブジェクトを原点付近に追加する。
    /// - Parameter type: "sphere" "box" "plane" "cylinder" "torus" "cone"
    /// - Parameter pos: 置く位置 (右クリックした場所など)。省略すると原点。
    func addObject(type: String, at pos: Vec3 = .zero) {
        recordUndo()
        // 既存の材質があれば最初のものを割り当て、無ければ新規作成する
        let matName = scene.materials.keys.sorted().first ?? addMaterial(name: "material")
        // 名前が重複しないよう連番を付ける
        let count = scene.objects.filter { $0.type == type }.count + 1
        var obj = ObjectConfig(type: type, name: "\(type)\(count)", material: matName)
        obj.transform = TransformConfig(position: arr(pos), rotation: [0, 0, 0], scale: [1, 1, 1])
        obj.visible = true
        switch type {
        case "sphere":   obj.radius = 1.0
        case "box":      obj.size = [2, 2, 2]
        case "plane":    obj.normal = [0, 1, 0]
        case "cylinder": obj.radius = 0.8; obj.height = 2.0
        case "cone":     obj.radius = 0.8; obj.height = 2.0
        case "torus":    obj.radius = 1.0; obj.innerRadius = 0.3
        case "sierpinski": obj.radius = 2.0; obj.levels = 3
        case "cubeframe":  obj.size = [2, 2, 2]; obj.innerRadius = 0.12
        case "holedcube":  obj.size = [2, 2, 2]; obj.innerRadius = 0.84
        case "gear":       obj.radius = 0.6; obj.innerRadius = 0.25; obj.levels = 36
        case "sdf":
            // 初期形: 箱を Y 軸まわりにねじったもの。形の式は JSON で自由に書き換えられる
            obj.sdf = SDFNode(type: "twist", k: 60, axis: "y",
                              children: [SDFNode(type: "box", size: [1.2, 2.4, 1.2])])
            obj.bounds = [1.6, 1.6, 1.6]
        default: break
        }
        scene.objects.append(obj)
        selection = .object(scene.objects.count - 1)
    }

    /// 3D モデル (glTF / GLB / OBJ / STL) をシーンに追加する。
    /// シーンファイルと同じフォルダ以下にあれば相対パス、そうでなければ絶対パスで記録する。
    func addModel(url: URL) {
        addObject(type: "mesh")
        guard case .object(let i) = selection, scene.objects.indices.contains(i) else { return }
        var path = url.path
        if let dir = fileURL?.deletingLastPathComponent().path, path.hasPrefix(dir + "/") {
            path = String(path.dropFirst(dir.count + 1))
        }
        scene.objects[i].mesh = MeshConfig(file: path, fit: 2, anchor: "bottom")
        scene.objects[i].name = url.deletingPathExtension().lastPathComponent
    }

    /// 光源を追加する。
    /// - Parameter type: "point" "directional" "spot" "area" "ambient"
    /// - Parameter pos: 置く位置。省略すると種類ごとの標準位置。
    func addLight(type: String, at pos: Vec3? = nil) {
        recordUndo()
        var l = LightConfig(type: type, color: [1, 1, 1], intensity: 10)
        l.castShadows = true
        switch type {
        case "point", "area":
            l.position = [0, 4, 0]
        case "spot":
            l.position = [0, 5, 0]; l.direction = [0, -1, 0]
            l.spotAngle = 25; l.spotFalloff = 10; l.intensity = 60
        case "directional":
            // 太陽光は位置を持たないが、エディタで掴めるよう表示用の位置を持たせる
            // (レンダラは directional の position を使わないので影響しない)
            l.position = [0, 6, 0]
            l.direction = [0.4, -1, -0.3]; l.intensity = 2.5
        case "ambient":
            l.intensity = 1; l.color = [0.15, 0.15, 0.2]; l.castShadows = false
        default: break
        }
        if let pos = pos, l.position != nil { l.position = arr(pos) }
        scene.lights.append(l)
        selection = .light(scene.lights.count - 1)
    }

    /// 選択中のものを削除する (カメラは削除不可)
    func deleteSelected() {
        switch selection {
        // 先に選択を外してから消す (選択が消えた物の番号を指したまま画面が描かれないように)
        case .object(let i) where i < scene.objects.count:
            recordUndo(); selection = .none; scene.objects.remove(at: i)
        case .light(let i) where i < scene.lights.count:
            recordUndo(); selection = .none; scene.lights.remove(at: i)
        default: break
        }
    }

    /// 選択中のものを複製する (Blender の Shift+D)。少しずらして置く。
    func duplicateSelected() {
        switch selection {
        case .object(let i) where i < scene.objects.count:
            recordUndo()
            var copy = scene.objects[i]
            copy.name = (copy.name ?? copy.type) + ".copy"
            var t = copy.transform ?? TransformConfig()
            t.position = arr(vec(t.position) + Vec3(0.5, 0, 0.5))
            copy.transform = t
            copy.animation = nil          // アニメは複製しない(位置が上書きされるため)
            scene.objects.append(copy)
            selection = .object(scene.objects.count - 1)
        case .light(let i) where i < scene.lights.count:
            recordUndo()
            var copy = scene.lights[i]
            if let p = copy.position { copy.position = arr(vec(p) + Vec3(0.5, 0, 0.5)) }
            copy.animation = nil
            scene.lights.append(copy)
            selection = .light(scene.lights.count - 1)
        default: break
        }
    }

    /// レンダリング用カメラを、いま見ている視点に合わせる
    /// (Blender の「ビューにカメラを合わせる」に相当)。
    func alignCamera(position: Vec3, target: Vec3) {
        recordUndo()
        scene.camera.position = arr(position)
        scene.camera.target = arr(target)
        scene.camera.focusDistance = (position - target).length
    }

    // =================================================================
    // MARK: - 材質(マテリアル)の管理
    // =================================================================

    /// 新しい材質を作って名前(キー)を返す。名前が被ったら連番を付ける。
    @discardableResult
    func addMaterial(name: String, type: String = "phong") -> String {
        var key = name
        var n = 1
        while scene.materials[key] != nil { n += 1; key = "\(name)\(n)" }
        scene.materials[key] = MaterialConfig(type: type, albedo: [0.8, 0.8, 0.8],
                                              specular: [0.5, 0.5, 0.5], shininess: 32)
        isDirty = true
        return key
    }

    /// 選択中オブジェクトが使っている材質のキー
    var selectedMaterialKey: String? {
        if case .object(let i) = selection, i < scene.objects.count {
            return scene.objects[i].material
        }
        return nil
    }

    /// 選択中オブジェクトに別の材質を割り当てる
    func assignMaterial(_ key: String) {
        guard case .object(let i) = selection, i < scene.objects.count else { return }
        recordUndo()
        scene.objects[i].material = key
    }

    // =================================================================
    // MARK: - 選択物の位置・回転・拡大率 (座標入力とマウス操作の共通窓口)
    // =================================================================
    // インスペクタの数値入力も、ビューポートのドラッグも、
    // ここを通して値を書き換えます。入口を1つにすると不具合が減ります。

    /// 選択物のワールド位置 (オブジェクト/光源/カメラ)。
    /// 読み出しは「現在時刻 currentTime での姿勢」を返すので、アニメーション中でも
    /// 画面に見えている位置と数値入力欄の値が一致します。
    var position: Vec3 {
        get {
            switch selection {
            case .object(let i) where i < scene.objects.count:
                return AnimEval.transform(of: scene.objects[i], at: currentTime).position
            case .light(let i) where i < scene.lights.count:
                return AnimEval.lightPosition(of: scene.lights[i], at: currentTime) ?? .zero
            case .camera:
                return AnimEval.cameraPose(of: scene.camera, at: currentTime).pos
            default: return .zero
            }
        }
        // 書き込みは AnimationEditing.swift の write〜 関数へ。
        // キーフレームがあれば「自動キー」、無ければ基本値を書き換えます。
        set {
            switch selection {
            case .object(let i) where i < scene.objects.count:
                writeObject(i) { $0.position = newValue }
            case .light(let i) where i < scene.lights.count:
                writeLight(i, position: newValue)
            case .camera:
                writeCamera(position: newValue)
            default: break
            }
        }
    }

    /// 選択オブジェクトの回転 (度, XYZ オイラー角)
    var rotation: Vec3 {
        get {
            if case .object(let i) = selection, i < scene.objects.count {
                return AnimEval.transform(of: scene.objects[i], at: currentTime).rotation
            }
            return .zero
        }
        set {
            if case .object(let i) = selection, i < scene.objects.count {
                writeObject(i) { $0.rotation = newValue }
            }
        }
    }

    /// 選択オブジェクトの拡大率
    var scale: Vec3 {
        get {
            if case .object(let i) = selection, i < scene.objects.count {
                return AnimEval.transform(of: scene.objects[i], at: currentTime).scale
            }
            return Vec3(1, 1, 1)
        }
        set {
            if case .object(let i) = selection, i < scene.objects.count {
                writeObject(i) { $0.scale = newValue }
            }
        }
    }

    /// スナップが有効なら値を step の倍数に丸める
    func snapped(_ v: Vec3) -> Vec3 {
        guard snapEnabled, snapStep > 0 else { return v }
        func r(_ x: Double) -> Double { (x / snapStep).rounded() * snapStep }
        return Vec3(r(v.x), r(v.y), r(v.z))
    }

    // =================================================================
    // MARK: - ファイル入出力
    // =================================================================

    func load(from url: URL) throws {
        let data = try Data(contentsOf: url)
        scene = try JSONDecoder().decode(SceneFile.self, from: data)
        ensureEditableLights()
        fileURL = url
        selection = .none
        undoStack.removeAll(); redoStack.removeAll()
        isDirty = false
    }

    /// メイン画面 (レンダラ) のシーンを、新しい未保存のシーンとして読み込む (自動生成した動きの編集用)
    func load(scene newScene: SceneFile, name: String) {
        stopPlay()
        scene = newScene
        ensureEditableLights()
        fileURL = nil
        suggestedName = name
        selection = .camera
        currentTime = 0
        undoStack.removeAll(); redoStack.removeAll()
        isDirty = true                          // まだファイルに保存していない
    }
    /// 位置を持たない太陽光 (平行光源) に、エディタで見て・掴めるための表示用の位置を付ける。
    /// (レンダラは平行光源の位置を使わないので、絵は変わらない。位置が無いと 3D ビューに出ず選べなかった)
    private func ensureEditableLights() {
        let c = vec(scene.camera.target)
        for i in scene.lights.indices where scene.lights[i].position == nil
            && ["directional", "sun"].contains(scene.lights[i].type) {
            let d = vec(scene.lights[i].direction, default: Vec3(0, -1, 0))
            let dir = d.lengthSquared > 1e-12 ? d.normalized : Vec3(0, -1, 0)
            scene.lights[i].position = arr(c - dir * 6)
        }
    }

    /// 未保存のシーンを保存するときの名前の候補
    var suggestedName: String?

    func save(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(scene).write(to: url)
        fileURL = url
        isDirty = false
    }
}
