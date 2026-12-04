import SwiftUI
import AppKit
import UniformTypeIdentifiers

// =====================================================================
// MaterialInspector.swift
// ---------------------------------------------------------------------
// 「材質」タブと「シーン」タブの中身です。
//
// 【学習ポイント】材質とオブジェクトは別のもの
//   シーンの JSON では、材質は名前(キー)つきの辞書 "materials" に入り、
//   各オブジェクトは材質の「名前」だけを持ちます。
//   → 同じ材質を複数のオブジェクトで共有できます。
//     (Blender のマテリアルスロット、Unity の Material アセットと同じ考え方)
//   注意: 共有している材質を編集すると、使っている全オブジェクトが変わります。
//         個別に変えたいときは「複製して割り当て」を使います。
//
// テクスチャの優先順位 (レンダラ MaterialFactory と同じ):
//   画像テクスチャ > チェッカー模様 > ベース色
// =====================================================================

struct MaterialInspector: View {
    @ObservedObject var state: EditorState
    /// オブジェクト未選択のとき、材質一覧から選んで編集するためのキー
    @State private var pickedKey: String?

    /// 材質の種類: (内部名, 表示名, 説明)
    static let types: [(String, String, String)] = [
        ("diffuse",  loc("拡散 (マット)"),    loc("つやのない表面。紙・粘土など")),
        ("phong",    loc("Phong (光沢)"),     loc("ハイライトのある表面。プラスチックなど")),
        ("metal",    loc("金属・鏡面"),       loc("光を反射する表面。ぼかし0で完全な鏡")),
        ("glass",    loc("ガラス (透明体)"),  loc("光が屈折する透明体。屈折率で見え方が変わる")),
        ("emissive", loc("発光体"),           loc("自ら光る表面。ネオンや電球など")),
        ("pbr",      loc("PBR (物理ベース)"), loc("粗さと金属度で表す現代的な材質"))
    ]

    /// いま編集している材質のキー
    private var key: String? {
        if let k = state.selectedMaterialKey, state.scene.materials[k] != nil { return k }
        if let k = pickedKey, state.scene.materials[k] != nil { return k }
        return state.scene.materials.keys.sorted().first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let key = key {
                editor(key)
            } else {
                Text(loc("材質がありません。「新規材質」で作成してください。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    // -----------------------------------------------------------------
    // MARK: 上部: 材質の選択・作成・複製
    // -----------------------------------------------------------------
    @ViewBuilder private var header: some View {
        let selectedObject: Int? = {
            if case .object(let i) = state.selection, state.scene.objects.indices.contains(i) { return i }
            return nil
        }()

        GroupBox(selectedObject == nil ? loc("材質一覧") : loc("このオブジェクトの材質")) {
            VStack(alignment: .leading, spacing: 6) {
                // 選択肢: オブジェクト選択中は「割り当て」、未選択時は「編集対象の切替」
                Picker("", selection: Binding<String>(
                    get: { key ?? "" },
                    set: { new in
                        if let i = selectedObject { state.objBinding(i, \.material, fallback: "").wrappedValue = new }
                        else { pickedKey = new }
                    })) {
                    ForEach(state.scene.materials.keys.sorted(), id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()

                HStack {
                    Button(loc("新規材質")) {
                        state.recordUndo()
                        let k = state.addMaterial(name: "material")
                        if let i = selectedObject { state.scene.objects[i].material = k } else { pickedKey = k }
                    }
                    Button(loc("複製して割り当て")) {
                        guard let src = key, let m = state.scene.materials[src] else { return }
                        state.recordUndo()
                        var k = src + ".copy", n = 1
                        while state.scene.materials[k] != nil { n += 1; k = src + ".copy\(n)" }
                        state.scene.materials[k] = m
                        if let i = selectedObject { state.scene.objects[i].material = k } else { pickedKey = k }
                    }
                }
                .font(.caption)

                // 共有の注意表示
                if let k = key {
                    let users = state.scene.objects.filter { $0.material == k }.count
                    if users > 1 {
                        Text(loc("⚠️ この材質は \(users) 個のオブジェクトで共有されています"))
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    // -----------------------------------------------------------------
    // MARK: 材質エディタ本体
    // -----------------------------------------------------------------
    @ViewBuilder private func editor(_ key: String) -> some View {
        let type = state.scene.materials[key]?.type ?? "diffuse"
        let info = Self.types.first { $0.0 == type }

        GroupBox(loc("種類")) {
            VStack(alignment: .leading, spacing: 4) {
                Picker("", selection: state.matBinding(key, \.type, fallback: "diffuse")) {
                    ForEach(Self.types, id: \.0) { Text($0.1).tag($0.0) }
                }
                .labelsHidden()
                Text(info?.2 ?? "").font(.caption2).foregroundStyle(.secondary)
            }
        }

        // --- 色 ---
        GroupBox(loc("色")) {
            VStack(alignment: .leading, spacing: 8) {
                if type == "emissive" {
                    ColorField(title: loc("発光色"), value: state.matVector(key, \.emission, default: Vec3(1, 1, 1)))
                    SliderField(title: loc("発光の強さ"), value: state.matNumber(key, \.emissionStrength, default: 1), range: 0...20)
                } else {
                    ColorField(title: type == "glass" ? loc("ガラスの色味") : loc("ベース色"),
                               value: state.matVector(key, \.albedo, default: .white))
                }
            }
        }

        // --- 種類ごとのパラメータ ---
        switch type {
        case "phong":
            GroupBox(loc("光沢")) {
                VStack(alignment: .leading, spacing: 8) {
                    ColorField(title: loc("ハイライトの色"), value: state.matVector(key, \.specular, default: Vec3(0.5, 0.5, 0.5)))
                    SliderField(title: loc("鋭さ"), value: state.matNumber(key, \.shininess, default: 32), range: 1...256)
                    SliderField(title: loc("反射率"), value: state.matNumber(key, \.reflectivity, default: 0), range: 0...1)
                }
            }
        case "metal":
            GroupBox(loc("金属・鏡面")) {
                VStack(alignment: .leading, spacing: 6) {
                    SliderField(title: loc("ぼかし"), value: state.matNumber(key, \.fuzz, default: 0), range: 0...1)
                    SliderField(title: loc("反射率"), value: state.matNumber(key, \.reflectivity, default: 1), range: 0...1)
                    Text(loc("ぼかし 0 = 完全な鏡、大きいほどブラシ仕上げ風")).font(.caption2).foregroundStyle(.secondary)
                }
            }
        case "glass":
            GroupBox(loc("屈折")) {
                VStack(alignment: .leading, spacing: 6) {
                    SliderField(title: loc("屈折率"), value: state.matNumber(key, \.ior, default: 1.5), range: 1...3)
                    HStack {   // よく使う値のプリセット
                        ForEach([(loc("水"), 1.33), (loc("ガラス"), 1.52), (loc("ダイヤ"), 2.42)], id: \.0) { name, v in
                            Button(name) { state.matNumber(key, \.ior, default: 1.5).wrappedValue = v }
                        }
                    }.font(.caption)
                }
            }
        case "pbr":
            GroupBox("PBR") {
                VStack(alignment: .leading, spacing: 6) {
                    SliderField(title: loc("粗さ"), value: state.matNumber(key, \.roughness, default: 0.5), range: 0...1)
                    SliderField(title: loc("金属度"), value: state.matNumber(key, \.metallic, default: 0), range: 0...1)
                    Text(loc("金属度が 0.5 を超えると金属として扱われます")).font(.caption2).foregroundStyle(.secondary)
                }
            }
        default:
            EmptyView()
        }

        // --- テクスチャ/チェッカー (発光体とガラスは未対応) ---
        if type != "emissive" && type != "glass" {
            TextureEditor(state: state, key: key)
            CheckerEditor(state: state, key: key)
        }
    }
}

// =====================================================================
// テクスチャ画像の編集
// =====================================================================

struct TextureEditor: View {
    @ObservedObject var state: EditorState
    let key: String

    var body: some View {
        let tex = state.scene.materials[key]?.texture
        GroupBox(loc("テクスチャ画像")) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                    Text(tex.map { ($0.file as NSString).lastPathComponent } ?? loc("なし"))
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(loc("選択…")) { chooseFile() }
                    if tex != nil { Button(loc("解除")) { setTexture(nil) } }
                }
                if tex != nil {
                    PropRow(title: loc("U の繰り返し"), value: uv(0), step: 0.02)
                    PropRow(title: loc("V の繰り返し"), value: uv(1), step: 0.02)
                    HStack {
                        Text(loc("はみ出し")).font(.caption).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
                        Picker("", selection: wrapBinding) {
                            Text(loc("繰り返し")).tag("repeat"); Text(loc("端を伸ばす")).tag("clamp"); Text(loc("反転")).tag("mirror")
                        }
                        .labelsHidden()
                    }
                    Text(loc("UV = 画像上の座標。繰り返しを 2 にすると画像が 2×2 に並びます。"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func setTexture(_ t: TextureConfig?) {
        state.recordUndo()
        state.scene.materials[key]?.texture = t
    }

    /// UV スケール (axis 0 = U, 1 = V)
    private func uv(_ axis: Int) -> Binding<Double> {
        Binding(
            get: { state.scene.materials[key]?.texture?.uvScale?[axis] ?? 1 },
            set: { v in
                guard var t = state.scene.materials[key]?.texture else { return }
                state.recordUndo(coalescing: "uv\(key)\(axis)")
                var s = t.uvScale ?? [1, 1]
                s[axis] = v
                t.uvScale = s
                state.scene.materials[key]?.texture = t
            })
    }

    private var wrapBinding: Binding<String> {
        Binding(
            get: { state.scene.materials[key]?.texture?.wrapMode ?? "repeat" },
            set: { v in
                guard var t = state.scene.materials[key]?.texture else { return }
                state.recordUndo()
                t.wrapMode = v
                state.scene.materials[key]?.texture = t
            })
    }

    /// 画像ファイルを選ぶ。シーンファイルと同じフォルダ以下なら相対パスで保存する
    /// (フォルダごと移動しても壊れない)。それ以外は絶対パス。
    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            var path = url.path
            if let base = state.fileURL?.deletingLastPathComponent().path, path.hasPrefix(base + "/") {
                path = String(path.dropFirst(base.count + 1))
            }
            var t = state.scene.materials[key]?.texture ?? TextureConfig(file: path)
            t.file = path
            setTexture(t)
        }
    }
}

// =====================================================================
// チェッカー模様の編集
// =====================================================================

struct CheckerEditor: View {
    @ObservedObject var state: EditorState
    let key: String

    var body: some View {
        let on = state.scene.materials[key]?.checkerboard != nil
        GroupBox(loc("チェッカー模様")) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(loc("使う (画像テクスチャが無いときだけ有効)"), isOn: Binding(
                    get: { on },
                    set: { v in
                        state.recordUndo()
                        state.scene.materials[key]?.checkerboard = v
                            ? CheckerboardConfig(colorA: [0.9, 0.9, 0.9], colorB: [0.15, 0.15, 0.15], scale: 4)
                            : nil
                    }))
                    .font(.caption)
                if on {
                    ColorField(title: loc("色 A"), value: color(\.colorA))
                    ColorField(title: loc("色 B"), value: color(\.colorB))
                    PropRow(title: loc("細かさ"), value: Binding(
                        get: { state.scene.materials[key]?.checkerboard?.scale ?? 4 },
                        set: { v in
                            state.recordUndo(coalescing: "cbs\(key)")
                            state.scene.materials[key]?.checkerboard?.scale = v
                        }), step: 0.02)
                }
            }
        }
    }

    private func color(_ kp: WritableKeyPath<CheckerboardConfig, [Double]>) -> Binding<Vec3> {
        Binding(
            get: { vec(state.scene.materials[key]?.checkerboard?[keyPath: kp], default: .white) },
            set: { v in
                state.recordUndo(coalescing: "cb\(key)\(kp)")
                state.scene.materials[key]?.checkerboard?[keyPath: kp] = arr(v)
            })
    }
}

// =====================================================================
// 「シーン」タブ: 画像サイズ・品質・背景・アニメーション全体
// =====================================================================

struct SceneInspector: View {
    @ObservedObject var state: EditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GroupBox(loc("レンダリング設定")) {
                VStack(alignment: .leading, spacing: 6) {
                    IntRow(title: loc("幅 (px)"),    value: state.sceneBinding(\.settings.width, fallback: 800))
                    IntRow(title: loc("高さ (px)"),  value: state.sceneBinding(\.settings.height, fallback: 600))
                    IntRow(title: loc("サンプル数"), value: state.sceneBinding(\.settings.samplesPerPixel, fallback: 64))
                    IntRow(title: loc("反射の深さ"), value: state.sceneBinding(\.settings.maxDepth, fallback: 8))
                    PropRow(title: loc("ガンマ"), value: state.sceneBinding(\.settings.gamma, fallback: 2.2), step: 0.01)
                    HStack {
                        Text(loc("トーンマップ")).font(.caption).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
                        Picker("", selection: state.sceneBinding(\.settings.toneMapping, fallback: "aces")) {
                            Text("ACES").tag("aces"); Text("Reinhard").tag("reinhard"); Text(loc("なし")).tag("none")
                        }
                        .labelsHidden()
                    }
                    Text(loc("サンプル数が多いほどきれいですが遅くなります (プレビュー: 4〜16 / 本番: 128〜)"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }

            GroupBox(loc("背景 (空)")) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("", selection: skyType) {
                        Text(loc("プロシージャル (空と太陽)")).tag("procedural")
                        Text(loc("グラデーション")).tag("gradient")
                        Text(loc("単色")).tag("color")
                    }
                    .labelsHidden()
                    if skyType.wrappedValue != "procedural" {
                        ColorField(title: skyType.wrappedValue == "color" ? loc("色") : loc("上の色"), value: skyTop)
                        if skyType.wrappedValue == "gradient" { ColorField(title: loc("下の色"), value: skyBottom) }
                    }
                    SliderField(title: loc("明るさ"), value: skyIntensity, range: 0...3)
                }
            }

            GroupBox(loc("アニメーション全体")) {
                VStack(alignment: .leading, spacing: 6) {
                    PropRow(title: loc("長さ (秒)"), value: duration, step: 0.05)
                    PropRow(title: loc("フレームレート"), value: fps, step: 0.2)
                    Text(loc("長さを変えると、最後のキーフレームより後ろは最後の姿勢のまま止まります。"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    // --- 背景 (skybox は Optional なので、nil のとき既定値で作り直しながら書き込む) ---
    private func editSky(_ key: String, _ change: @escaping (inout SkyboxConfig) -> Void) {
        state.recordUndo(coalescing: key)
        var s = state.scene.skybox ?? SkyboxConfig(type: "procedural")
        change(&s)
        state.scene.skybox = s
    }
    private var skyType: Binding<String> {
        Binding(get: { state.scene.skybox?.type ?? "procedural" },
                set: { v in editSky("skyType") { $0.type = v } })
    }
    private var skyIntensity: Binding<Double> {
        Binding(get: { state.scene.skybox?.intensity ?? 1 },
                set: { v in editSky("skyI") { $0.intensity = v } })
    }
    private var skyTop: Binding<Vec3> {
        Binding(get: { state.scene.skybox?.topColorVec ?? Vec3(0.5, 0.7, 1) },
                set: { v in editSky("skyTop") { $0.topColor = arr(v) } })
    }
    private var skyBottom: Binding<Vec3> {
        Binding(get: { state.scene.skybox?.bottomColorVec ?? Vec3(1, 1, 1) },
                set: { v in editSky("skyBottom") { $0.bottomColor = arr(v) } })
    }

    // --- アニメーション全体 (長さを変えるとき endTime も揃える) ---
    private var duration: Binding<Double> {
        Binding(get: { state.scene.animation?.duration ?? 5 },
                set: { v in
                    state.recordUndo(coalescing: "animDur")
                    var a = state.scene.animation ?? AnimationConfig(duration: 5, fps: 24)
                    a.duration = max(0.1, v)
                    a.startTime = 0
                    a.endTime = a.duration       // レンダラは endTime を優先して使うため揃える
                    state.scene.animation = a
                })
    }
    private var fps: Binding<Double> {
        Binding(get: { state.scene.animation?.fps ?? 24 },
                set: { v in
                    state.recordUndo(coalescing: "animFps")
                    var a = state.scene.animation ?? AnimationConfig(duration: 5, fps: 24)
                    a.fps = min(120, max(1, v.rounded()))
                    state.scene.animation = a
                })
    }
}

/// 整数入力の1行
struct IntRow: View {
    let title: String
    @Binding var value: Int
    var body: some View {
        HStack {
            Text(title).font(.caption).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
            TextField("", value: $value, format: .number)
                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
        }
    }
}
