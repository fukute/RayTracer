import SwiftUI
import AppKit

// =====================================================================
// EditorBindings.swift
// ---------------------------------------------------------------------
// SwiftUI の入力部品 (TextField, Slider, ColorPicker …) を
// EditorState 内のシーンデータにつなぐための Binding 作成ヘルパー。
//
// 【学習ポイント】Binding とキーパス
//   Binding<T> は「値の読み書きの窓口」です。入力部品は Binding を通して
//   値を表示し、ユーザーが変更すると Binding 経由で書き戻します。
//   ここでは書き戻す直前に必ず Undo 履歴を保存するよう包んでいます。
//
//   WritableKeyPath<ObjectConfig, Double?> のような「キーパス」は、
//   「ObjectConfig の radius プロパティ」を値として持ち回す仕組みです。
//   同じ処理を radius / height / innerRadius … に使い回せます。
//
//   また、オブジェクトを削除した直後に古い Binding が呼ばれてもクラッシュ
//   しないよう、毎回インデックスが有効かを確認しています。
// =====================================================================

extension EditorState {

    // -----------------------------------------------------------------
    // 共通の作成関数: 有効性チェック + Undo 保存つきの Binding
    // -----------------------------------------------------------------
    private func makeBinding<T>(valid: @escaping () -> Bool,
                                get: @escaping () -> T,
                                set: @escaping (T) -> Void,
                                fallback: T, key: String) -> Binding<T> {
        Binding(
            get: { valid() ? get() : fallback },
            set: { [weak self] newValue in
                guard let self = self, valid() else { return }
                self.recordUndo(coalescing: key)     // 変更の直前に履歴へ保存
                set(newValue)
            })
    }

    // =================================================================
    // MARK: - オブジェクト (objects[i])
    // =================================================================

    /// 必須プロパティ用 (例: material, visible)
    func objBinding<T>(_ i: Int, _ kp: WritableKeyPath<ObjectConfig, T>, fallback: T) -> Binding<T> {
        makeBinding(valid: { [unowned self] in self.scene.objects.indices.contains(i) },
                    get: { [unowned self] in self.scene.objects[i][keyPath: kp] },
                    set: { [unowned self] in self.scene.objects[i][keyPath: kp] = $0 },
                    fallback: fallback, key: "obj\(i)\(kp)")
    }

    /// Double? 用 (nil のときは default を表示)
    func objNumber(_ i: Int, _ kp: WritableKeyPath<ObjectConfig, Double?>, default d: Double) -> Binding<Double> {
        makeBinding(valid: { [unowned self] in self.scene.objects.indices.contains(i) },
                    get: { [unowned self] in self.scene.objects[i][keyPath: kp] ?? d },
                    set: { [unowned self] in self.scene.objects[i][keyPath: kp] = $0 },
                    fallback: d, key: "obj\(i)\(kp)")
    }

    /// [Double]? を Vec3 として扱う (size, normal など)
    func objVector(_ i: Int, _ kp: WritableKeyPath<ObjectConfig, [Double]?>, default d: Vec3) -> Binding<Vec3> {
        makeBinding(valid: { [unowned self] in self.scene.objects.indices.contains(i) },
                    get: { [unowned self] in vec(self.scene.objects[i][keyPath: kp], default: d) },
                    set: { [unowned self] in self.scene.objects[i][keyPath: kp] = arr($0) },
                    fallback: d, key: "obj\(i)\(kp)")
    }

    /// オブジェクト名
    func objName(_ i: Int) -> Binding<String> {
        makeBinding(valid: { [unowned self] in self.scene.objects.indices.contains(i) },
                    get: { [unowned self] in self.scene.objects[i].name ?? self.scene.objects[i].type },
                    set: { [unowned self] in self.scene.objects[i].name = $0 },
                    fallback: "", key: "name\(i)")
    }

    // =================================================================
    // MARK: - 光源 (lights[i])
    // =================================================================

    func lightBinding<T>(_ i: Int, _ kp: WritableKeyPath<LightConfig, T>, fallback: T) -> Binding<T> {
        makeBinding(valid: { [unowned self] in self.scene.lights.indices.contains(i) },
                    get: { [unowned self] in self.scene.lights[i][keyPath: kp] },
                    set: { [unowned self] in self.scene.lights[i][keyPath: kp] = $0 },
                    fallback: fallback, key: "light\(i)\(kp)")
    }

    func lightNumber(_ i: Int, _ kp: WritableKeyPath<LightConfig, Double?>, default d: Double) -> Binding<Double> {
        makeBinding(valid: { [unowned self] in self.scene.lights.indices.contains(i) },
                    get: { [unowned self] in self.scene.lights[i][keyPath: kp] ?? d },
                    set: { [unowned self] in self.scene.lights[i][keyPath: kp] = $0 },
                    fallback: d, key: "light\(i)\(kp)")
    }

    func lightFlag(_ i: Int, _ kp: WritableKeyPath<LightConfig, Bool?>, default d: Bool) -> Binding<Bool> {
        makeBinding(valid: { [unowned self] in self.scene.lights.indices.contains(i) },
                    get: { [unowned self] in self.scene.lights[i][keyPath: kp] ?? d },
                    set: { [unowned self] in self.scene.lights[i][keyPath: kp] = $0 },
                    fallback: d, key: "light\(i)\(kp)")
    }

    /// 色など必須の [Double] を Vec3 として扱う
    func lightColor(_ i: Int) -> Binding<Vec3> {
        makeBinding(valid: { [unowned self] in self.scene.lights.indices.contains(i) },
                    get: { [unowned self] in vec(self.scene.lights[i].color, default: .white) },
                    set: { [unowned self] in self.scene.lights[i].color = arr($0) },
                    fallback: .white, key: "lightcolor\(i)")
    }

    func lightVector(_ i: Int, _ kp: WritableKeyPath<LightConfig, [Double]?>, default d: Vec3) -> Binding<Vec3> {
        makeBinding(valid: { [unowned self] in self.scene.lights.indices.contains(i) },
                    get: { [unowned self] in vec(self.scene.lights[i][keyPath: kp], default: d) },
                    set: { [unowned self] in self.scene.lights[i][keyPath: kp] = arr($0) },
                    fallback: d, key: "light\(i)\(kp)")
    }

    // =================================================================
    // MARK: - 材質 (materials[name])
    // =================================================================

    func matBinding<T>(_ name: String, _ kp: WritableKeyPath<MaterialConfig, T>, fallback: T) -> Binding<T> {
        makeBinding(valid: { [unowned self] in self.scene.materials[name] != nil },
                    get: { [unowned self] in self.scene.materials[name]![keyPath: kp] },
                    set: { [unowned self] in self.scene.materials[name]![keyPath: kp] = $0 },
                    fallback: fallback, key: "mat\(name)\(kp)")
    }

    func matNumber(_ name: String, _ kp: WritableKeyPath<MaterialConfig, Double?>, default d: Double) -> Binding<Double> {
        makeBinding(valid: { [unowned self] in self.scene.materials[name] != nil },
                    get: { [unowned self] in self.scene.materials[name]![keyPath: kp] ?? d },
                    set: { [unowned self] in self.scene.materials[name]![keyPath: kp] = $0 },
                    fallback: d, key: "mat\(name)\(kp)")
    }

    func matVector(_ name: String, _ kp: WritableKeyPath<MaterialConfig, [Double]?>, default d: Vec3) -> Binding<Vec3> {
        makeBinding(valid: { [unowned self] in self.scene.materials[name] != nil },
                    get: { [unowned self] in vec(self.scene.materials[name]![keyPath: kp], default: d) },
                    set: { [unowned self] in self.scene.materials[name]![keyPath: kp] = arr($0) },
                    fallback: d, key: "mat\(name)\(kp)")
    }

    // =================================================================
    // MARK: - カメラ / シーン全体
    // =================================================================

    func cameraBinding<T>(_ kp: WritableKeyPath<CameraConfig, T>, fallback: T) -> Binding<T> {
        makeBinding(valid: { true },
                    get: { [unowned self] in self.scene.camera[keyPath: kp] },
                    set: { [unowned self] in self.scene.camera[keyPath: kp] = $0 },
                    fallback: fallback, key: "camera\(kp)")
    }

    func cameraVector(_ kp: WritableKeyPath<CameraConfig, [Double]>) -> Binding<Vec3> {
        makeBinding(valid: { true },
                    get: { [unowned self] in vec(self.scene.camera[keyPath: kp]) },
                    set: { [unowned self] in self.scene.camera[keyPath: kp] = arr($0) },
                    fallback: .zero, key: "camera\(kp)")
    }

    func sceneBinding<T>(_ kp: WritableKeyPath<SceneFile, T>, fallback: T) -> Binding<T> {
        makeBinding(valid: { true },
                    get: { [unowned self] in self.scene[keyPath: kp] },
                    set: { [unowned self] in self.scene[keyPath: kp] = $0 },
                    fallback: fallback, key: "scene\(kp)")
    }

    // =================================================================
    // MARK: - 選択物の位置・回転・拡大率 (数値入力用)
    // =================================================================
    // マウス操作と同じ position / rotation / scale プロパティを通すので、
    // 数値入力でもアニメーションの自動キー登録が働きます。

    var positionBinding: Binding<Vec3> {
        Binding(get: { [unowned self] in self.position },
                set: { [unowned self] in self.recordUndo(coalescing: "position"); self.position = $0 })
    }
    var rotationBinding: Binding<Vec3> {
        Binding(get: { [unowned self] in self.rotation },
                set: { [unowned self] in self.recordUndo(coalescing: "rotation"); self.rotation = $0 })
    }
    var scaleBinding: Binding<Vec3> {
        Binding(get: { [unowned self] in self.scale },
                set: { [unowned self] in self.recordUndo(coalescing: "scale"); self.scale = $0 })
    }
}

// =====================================================================
// 入力部品
// =====================================================================

/// 数値入力欄。ラベルを左右にドラッグして値を変えることもできる
/// (Blender / Unity の数値フィールドと同じ操作)。
struct NumField: View {
    let label: String
    @Binding var value: Double
    var step: Double = 0.05                 // ドラッグ1ピクセルあたりの変化量
    var labelColor: Color = .secondary
    var labelWidth: CGFloat = 12            // 「半径」など長いラベルのときは広げる

    /// ドラッグ開始時の値 (開始値 + 移動量で計算して誤差を防ぐ)
    @State private var dragBase: Double?

    var body: some View {
        HStack(spacing: 3) {
            Text(label)
                .font(labelWidth > 20 ? .caption : .caption2.bold())
                .foregroundStyle(labelColor)
                .frame(width: labelWidth, alignment: .leading)
                .contentShape(Rectangle())
                .help(loc("左右にドラッグして値を変更"))
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { g in
                            if dragBase == nil { dragBase = value }
                            value = dragBase! + Double(g.translation.width) * step
                        }
                        .onEnded { _ in dragBase = nil })
            TextField("", value: $value, format: .number.precision(.fractionLength(0...3)))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(minWidth: 44)
        }
    }
}

/// X / Y / Z の3つの数値入力欄
struct VecField: View {
    let title: String
    @Binding var value: Vec3
    var step: Double = 0.05
    var labels = ["X", "Y", "Z"]
    /// 「方位」など 2 文字以上のラベルなら広げる
    private var labelWidth: CGFloat { labels.contains { $0.count > 1 } ? 26 : 12 }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !title.isEmpty { Text(title).font(.caption).foregroundStyle(.secondary) }
            HStack(spacing: 6) {
                NumField(label: labels[0], value: component(0), step: step, labelColor: .red, labelWidth: labelWidth)
                NumField(label: labels[1], value: component(1), step: step, labelColor: .green, labelWidth: labelWidth)
                NumField(label: labels[2], value: component(2), step: step, labelColor: .blue, labelWidth: labelWidth)
            }
        }
    }

    /// Vec3 の i 番目の成分だけを読み書きする Binding
    private func component(_ i: Int) -> Binding<Double> {
        Binding(get: { value[i] },
                set: { var v = value; v[i] = $0; value = v })
    }
}

/// 色の編集欄: カラーピッカー + R/G/B の数値入力 (0〜1)
struct ColorField: View {
    let title: String
    @Binding var value: Vec3

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                ColorPicker("", selection: colorBinding, supportsOpacity: false).labelsHidden()
            }
            HStack(spacing: 6) {
                NumField(label: "R", value: component(0), step: 0.005, labelColor: .red)
                NumField(label: "G", value: component(1), step: 0.005, labelColor: .green)
                NumField(label: "B", value: component(2), step: 0.005, labelColor: .blue)
            }
        }
    }

    private func component(_ i: Int) -> Binding<Double> {
        Binding(get: { value[i] }, set: { var v = value; v[i] = $0; value = v })
    }

    /// Vec3 (0〜1) と SwiftUI の Color を相互変換
    private var colorBinding: Binding<Color> {
        Binding(
            get: { Color(.sRGB, red: min(max(value.x, 0), 1), green: min(max(value.y, 0), 1),
                         blue: min(max(value.z, 0), 1)) },
            set: { newColor in
                let ns = NSColor(newColor).usingColorSpace(.sRGB) ?? .white
                value = Vec3(Double(ns.redComponent), Double(ns.greenComponent), Double(ns.blueComponent))
            })
    }
}

/// 数値1つ + スライダーの欄
struct SliderField: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1

    var body: some View {
        HStack {
            Text(title).font(.caption).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
            Slider(value: $value, in: range)
            TextField("", value: $value, format: .number.precision(.fractionLength(0...2)))
                .textFieldStyle(.roundedBorder).frame(width: 52).multilineTextAlignment(.trailing)
        }
    }
}
