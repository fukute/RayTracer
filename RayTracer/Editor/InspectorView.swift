import SwiftUI

// =====================================================================
// InspectorView.swift
// ---------------------------------------------------------------------
// 右側のプロパティパネル (Blender の Properties / Unity の Inspector)。
// 選択中の要素の数値を、座標入力で編集できます。
// マウスで動かした結果もここの数値にリアルタイムで反映されます。
//
// タブ: [オブジェクト] [材質] [シーン]
//   オブジェクト … 選択したオブジェクト/光源/カメラの設定 (このファイル)
//   材質        … 色・テクスチャ・材質の種類 (MaterialInspector.swift)
//   シーン      … 画像サイズ・背景など全体設定 (MaterialInspector.swift)
// =====================================================================

struct InspectorView: View {
    @ObservedObject var state: EditorState

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $state.inspectorTab) {
                ForEach(InspectorTab.allCases, id: \.self) { Text($0.localizedName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch state.inspectorTab {
                    case .object:   SelectionPropsView(state: state)
                    case .material: MaterialInspector(state: state)
                    case .scene:    SceneInspector(state: state)
                    }
                }
                .padding(10)
            }
        }
    }
}

/// 選択の種類 (オブジェクト/光源/カメラ) に応じて表示を切り替える
struct SelectionPropsView: View {
    @ObservedObject var state: EditorState

    var body: some View {
        switch state.selection {
        case .object(let i) where state.scene.objects.indices.contains(i):
            ObjectPropsView(state: state, i: i)
        case .light(let i) where state.scene.lights.indices.contains(i):
            LightPropsView(state: state, i: i)
        case .camera:
            CameraPropsView(state: state)
        default:
            Text(loc("ビューまたはアウトライナーで\nオブジェクト・光源・カメラを選択してください。\n右クリックで追加メニューを開けます。"))
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

// ---------------------------------------------------------------------
// 共通の小さな部品
// ---------------------------------------------------------------------

/// 「ラベル + 数値入力」の1行
struct PropRow: View {
    let title: String
    @Binding var value: Double
    var step: Double = 0.05
    var body: some View {
        NumField(label: title, value: $value, step: step, labelWidth: 78)
    }
}

/// 現在時刻にキーフレームを挿入/削除するボタン
struct KeyframeButtons: View {
    @ObservedObject var state: EditorState
    var body: some View {
        HStack {
            Button {
                state.insertKeyframe()
            } label: {
                Label(String(format: loc("キーフレーム挿入 (%.2fs)"), state.currentTime), systemImage: "diamond.fill")
            }
            Button(loc("削除")) { state.deleteKeyframe() }
                .disabled(!state.hasKeyframe())
        }
        .font(.caption)
    }
}

// =====================================================================
// オブジェクトのプロパティ
// =====================================================================

struct ObjectPropsView: View {
    @ObservedObject var state: EditorState
    let i: Int

    // 削除した直後は、親の画面が切り替わる前にこの画面が古い番号 i のまま描かれることがある。
    // そのとき scene.objects[i] を読むと範囲外で止まるので、必ず番号を確かめてから表示する。
    var body: some View {
        if state.scene.objects.indices.contains(i) { content(state.scene.objects[i]) }
    }

    @ViewBuilder
    private func content(_ obj: ObjectConfig) -> some View {
        let typeName = EditorCatalog.objects.first { $0.0 == obj.type }?.1 ?? obj.type

        VStack(alignment: .leading, spacing: 10) {
            // --- 基本 ---
            GroupBox(loc("基本")) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(loc("名前")).font(.caption).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
                        TextField("", text: state.objName(i)).textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text(loc("種類")).font(.caption).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
                        Text(typeName).font(.caption)
                    }
                    Toggle(loc("表示する"), isOn: Binding(
                        get: { state.scene.objects.indices.contains(i) ? state.scene.objects[i].visible != false : true },
                        set: { v in
                            guard state.scene.objects.indices.contains(i) else { return }
                            state.recordUndo()
                            state.scene.objects[i].visible = v
                        }))
                        .font(.caption)
                }
            }

            // --- 形状 (種類ごとに違うパラメータ) ---
            GroupBox(loc("形状")) {
                VStack(alignment: .leading, spacing: 6) {
                    switch obj.type {
                    case "sphere":
                        PropRow(title: loc("半径"), value: state.objNumber(i, \.radius, default: 1))
                    case "box":
                        VecField(title: loc("サイズ (幅・高さ・奥行き)"), value: state.objVector(i, \.size, default: Vec3(2, 2, 2)))
                    case "plane":
                        VecField(title: loc("法線 (面の向き)"), value: state.objVector(i, \.normal, default: Vec3(0, 1, 0)))
                    case "cylinder", "cone":
                        PropRow(title: loc("半径"), value: state.objNumber(i, \.radius, default: 1))
                        PropRow(title: loc("高さ"), value: state.objNumber(i, \.height, default: 2))
                    case "torus":
                        PropRow(title: loc("大きい半径"), value: state.objNumber(i, \.radius, default: 1))
                        PropRow(title: loc("管の半径"), value: state.objNumber(i, \.innerRadius, default: 0.3))
                    case "sierpinski":
                        PropRow(title: loc("1辺の長さ"), value: state.objNumber(i, \.radius, default: 2))
                        // 再帰の深さ (0〜5)。大きいほど細かいが重くなる (三角形数 = 4×4^深さ)
                        PropRow(title: loc("再帰の深さ (0〜5)"), value: Binding(
                            get: { Double(state.scene.objects.indices.contains(i) ? (state.scene.objects[i].levels ?? 3) : 3) },
                            set: { v in
                                guard state.scene.objects.indices.contains(i) else { return }
                                state.recordUndo(coalescing: "levels")
                                state.scene.objects[i].levels = Int(Swift.max(0, Swift.min(5, v.rounded())))
                            }))
                    case "sdf":
                        VecField(title: loc("描画範囲 (半サイズ)"), value: state.objVector(i, \.bounds, default: Vec3(2, 2, 2)))
                        PropRow(title: loc("刻み係数 (小さいほど正確)"), value: state.objNumber(i, \.stepScale, default: 0.7))
                        Text(loc("形の式 (和・差・積・ねじれ等) は JSON の sdf で編集します"))
                            .font(.caption).foregroundStyle(.secondary)
                    case "voxel", "mesh":
                        Text(loc("形状データは JSON (voxels / mesh) で指定します"))
                            .font(.caption).foregroundStyle(.secondary)
                    case "holedcube":
                        VecField(title: loc("サイズ (1辺は X の値)"), value: state.objVector(i, \.size, default: Vec3(2, 2, 2)))
                        PropRow(title: loc("穴の球の半径"), value: state.objNumber(i, \.innerRadius, default: 0.84))
                    case "gear":
                        PropRow(title: loc("輪の半径"), value: state.objNumber(i, \.radius, default: 0.6))
                        PropRow(title: loc("管の半径"), value: state.objNumber(i, \.innerRadius, default: 0.25))
                    case "cubeframe":
                        VecField(title: loc("サイズ (1辺は X の値)"), value: state.objVector(i, \.size, default: Vec3(2, 2, 2)))
                        PropRow(title: loc("棒の半径"), value: state.objNumber(i, \.innerRadius, default: 0.12))
                    default:
                        Text(loc("パラメータなし")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            // --- 変形: 数値入力。マウス操作の結果もここに反映される ---
            GroupBox(loc("変形 (Transform)")) {
                VStack(alignment: .leading, spacing: 8) {
                    VecField(title: loc("位置"), value: state.positionBinding, step: 0.02)
                    if obj.type == "plane" {
                        Text(loc("無限平面は位置と法線だけが使われます (回転・拡大は無効)"))
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        VecField(title: loc("回転 (度)"), value: state.rotationBinding, step: 0.5)
                        VecField(title: loc("拡大率"), value: state.scaleBinding, step: 0.01)
                    }
                }
            }

            // --- 材質へのショートカット ---
            GroupBox(loc("材質")) {
                HStack {
                    Picker("", selection: state.objBinding(i, \.material, fallback: "")) {
                        ForEach(state.scene.materials.keys.sorted(), id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    Button(loc("編集…")) { state.inspectorTab = .material }
                }
            }

            GroupBox(loc("アニメーション")) { KeyframeButtons(state: state) }
        }
    }
}

// =====================================================================
// 光源のプロパティ
// =====================================================================

struct LightPropsView: View {
    @ObservedObject var state: EditorState
    let i: Int

    // 削除した直後に古い番号 i のまま描かれても止まらないよう、番号を確かめてから表示する
    var body: some View {
        if state.scene.lights.indices.contains(i) { content(state.scene.lights[i]) }
    }

    @ViewBuilder
    private func content(_ light: LightConfig) -> some View {
        let typeName = EditorCatalog.lights.first { $0.0 == light.type }?.1 ?? light.type
        let hasDirection = ["directional", "sun", "spot"].contains(light.type)
        let intensity = state.lightBinding(i, \.intensity, fallback: 1)

        VStack(alignment: .leading, spacing: 10) {
            GroupBox(loc("光源: \(typeName)")) {
                VStack(alignment: .leading, spacing: 8) {
                    ColorField(title: loc("色"), value: state.lightColor(i))
                    // 強さは数値欄に直接入力できる (スライダーの範囲より大きい値も可)
                    SliderField(title: loc("強さ"), value: intensity,
                                range: 0...Swift.max(100, intensity.wrappedValue * 1.5))
                    if light.type != "ambient" {
                        Toggle(loc("影を落とす"), isOn: state.lightFlag(i, \.castShadows, default: true)).font(.caption)
                    }
                }
            }

            // 位置・向き (環境光は位置を持たない)。太陽光の位置はエディタで掴むための表示用
            if light.type != "ambient" {
                GroupBox(loc("位置・向き")) {
                    VStack(alignment: .leading, spacing: 8) {
                        VecField(title: light.type == "directional" || light.type == "sun"
                                    ? loc("位置 (表示用。太陽光の明るさには影響しない)") : loc("位置"),
                                 value: state.positionBinding, step: 0.02)
                        if hasDirection {
                            VecField(title: loc("光の進む向き (ベクトル)"),
                                     value: state.lightVector(i, \.direction, default: Vec3(0, -1, 0)), step: 0.02)
                            AngleFields(value: state.lightAngleBinding(i))
                            Text(loc("方位: +Z 方向が 0°、右回り / 仰角: 下向きはマイナス (真下 = -90°)"))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // 種類ごとの追加パラメータ
            switch light.type {
            case "point":
                GroupBox(loc("ソフトシャドウ")) {
                    PropRow(title: loc("光源の半径"), value: state.lightNumber(i, \.radius, default: 0), step: 0.01)
                }
            case "area":
                GroupBox(loc("面光源")) {
                    PropRow(title: loc("パネルの大きさ"), value: state.lightNumber(i, \.radius, default: 1), step: 0.01)
                }
            case "directional", "sun":
                GroupBox(loc("ソフトシャドウ")) {
                    PropRow(title: loc("影のぼかし"), value: state.lightNumber(i, \.radius, default: 0), step: 0.005)
                }
            case "spot":
                GroupBox(loc("スポットライト")) {
                    VStack(alignment: .leading, spacing: 6) {
                        PropRow(title: loc("照射角 (度)"), value: state.lightNumber(i, \.spotAngle, default: 30), step: 0.2)
                        PropRow(title: loc("ぼかし (度)"), value: state.lightNumber(i, \.spotFalloff, default: 10), step: 0.2)
                        PropRow(title: loc("光源の半径"), value: state.lightNumber(i, \.radius, default: 0), step: 0.01)
                    }
                }
            default:
                EmptyView()
            }

            if light.type != "ambient" {
                GroupBox(loc("アニメーション")) { KeyframeButtons(state: state) }
            }
        }
    }
}

// =====================================================================
// カメラのプロパティ
// =====================================================================

struct CameraPropsView: View {
    @ObservedObject var state: EditorState

    var body: some View {
        // focusDistance は Double? なので、nil のときは「距離 = 位置と注視点の間」を表示する
        let focus = state.cameraBinding(\.focusDistance, fallback: nil)
        let focusValue = Binding<Double>(
            get: { focus.wrappedValue ?? (vec(state.scene.camera.position) - vec(state.scene.camera.target)).length },
            set: { focus.wrappedValue = $0 })

        VStack(alignment: .leading, spacing: 10) {
            GroupBox(loc("レンダリングカメラ")) {
                VStack(alignment: .leading, spacing: 8) {
                    VecField(title: loc("位置 (視点)"), value: state.positionBinding, step: 0.02)
                    VecField(title: loc("注視点 (見ている場所)"), value: state.cameraTargetBinding, step: 0.02)
                }
            }
            GroupBox(loc("カメラの角度 (注視点のまわり)")) {
                VStack(alignment: .leading, spacing: 8) {
                    VecField(title: loc("方位角 (度) / 仰角 (度) / 距離"), value: state.cameraOrbitBinding, step: 0.5,
                             labels: [loc("方位"), loc("仰角"), loc("距離")])
                    PropRow(title: loc("傾き (度)"), value: state.cameraRollBinding, step: 0.5)
                    Text(loc("方位: +Z 側から見て 0°、右回り / 仰角: 上から見下ろすとプラス。注視点を中心にカメラが回ります。動きがあるときは現在時刻のキーになります。"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            GroupBox(loc("レンズ")) {
                VStack(alignment: .leading, spacing: 6) {
                    SliderField(title: loc("画角 (度)"), value: state.cameraBinding(\.fov, fallback: 45), range: 10...120)
                    SliderField(title: loc("絞り (ぼけ)"), value: state.cameraBinding(\.aperture, fallback: 0), range: 0...1)
                    PropRow(title: loc("ピント距離"), value: focusValue, step: 0.02)
                }
            }
            Text(loc("3Dビューを右クリック →「この視点をレンダリングカメラに設定」で、見ている視点にカメラを合わせられます。"))
                .font(.caption2).foregroundStyle(.secondary)
            GroupBox(loc("アニメーション")) { KeyframeButtons(state: state) }
        }
    }
}


/// 光の向きの角度 (方位・仰角) の 2 つの数値欄
struct AngleFields: View {
    @Binding var value: Vec3
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(loc("光の向き (角度)")).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                NumField(label: loc("方位"), value: Binding(get: { value.x }, set: { var v = value; v.x = $0; value = v }),
                         step: 0.5, labelColor: .orange, labelWidth: 26)
                NumField(label: loc("仰角"), value: Binding(get: { value.y }, set: { var v = value; v.y = $0; value = v }),
                         step: 0.5, labelColor: .orange, labelWidth: 26)
            }
        }
    }
}
