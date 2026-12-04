import SwiftUI

// =====================================================================
// OutlinerView.swift
// ---------------------------------------------------------------------
// 左側の一覧パネル (Blender の Outliner / Unity の Hierarchy)。
// シーンにあるオブジェクト・光源・カメラが一覧表示され、
// クリックで選択、目のアイコンで表示/非表示、右クリックで複製・削除ができます。
// ビューでの選択と常に同期します (どちらも state.selection を共有しているため)。
// =====================================================================

struct OutlinerView: View {
    @ObservedObject var state: EditorState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(loc("アウトライナー")).font(.headline)
                Spacer()
                addMenu
            }
            .padding(8)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    sectionTitle(loc("オブジェクト (\(state.scene.objects.count))"))
                    ForEach(Array(state.scene.objects.enumerated()), id: \.offset) { i, obj in
                        row(icon: objectIcon(obj.type), title: obj.name ?? obj.type,
                            sel: .object(i), hidden: obj.visible == false, canToggle: true)
                    }

                    sectionTitle(loc("光源 (\(state.scene.lights.count))"))
                    ForEach(Array(state.scene.lights.enumerated()), id: \.offset) { i, l in
                        let name = EditorCatalog.lights.first { $0.0 == l.type }?.1 ?? l.type
                        // 環境光は3Dビューに出ないので、一覧からだけ選べる
                        row(icon: lightIcon(l.type), title: "\(name) \(i + 1)", sel: .light(i),
                            hidden: false, canToggle: false)
                    }

                    sectionTitle(loc("カメラ"))
                    row(icon: "camera", title: loc("レンダリングカメラ"), sel: .camera, hidden: false, canToggle: false)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // -----------------------------------------------------------------
    // 追加メニュー (ツールバーの「＋」)
    // -----------------------------------------------------------------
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
        } label: {
            Image(systemName: "plus")
        }
        .menuStyle(.borderlessButton)
        .frame(width: 28)
        .help(loc("オブジェクト・光源を追加"))
    }

    // -----------------------------------------------------------------
    // 1行分の表示
    // -----------------------------------------------------------------
    private func sectionTitle(_ s: String) -> some View {
        Text(s).font(.caption.bold()).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 2)
    }

    private func row(icon: String, title: String, sel: Selection, hidden: Bool, canToggle: Bool) -> some View {
        let selected = state.selection == sel
        return HStack(spacing: 6) {
            Image(systemName: icon).frame(width: 18).foregroundStyle(selected ? .white : .secondary)
            Text(title).lineLimit(1).foregroundStyle(selected ? .white : (hidden ? .secondary : .primary))
            Spacer()
            if canToggle, case .object(let i) = sel {
                // 目のアイコン: 非表示にするとレンダリングにも映らない
                Button {
                    guard state.scene.objects.indices.contains(i) else { return }
                    state.recordUndo()
                    state.scene.objects[i].visible = hidden   // 今 hidden なら true(表示)に
                } label: {
                    Image(systemName: hidden ? "eye.slash" : "eye")
                        .foregroundStyle(selected ? .white : .secondary)
                }
                .buttonStyle(.plain)
                .help(hidden ? loc("表示する") : loc("非表示にする"))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(selected ? Color.accentColor : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { state.selection = sel }
        .contextMenu {
            Button(loc("プロパティを編集")) { state.selection = sel; state.inspectorTab = .object }
            if case .object = sel {
                Button(loc("材質を編集")) { state.selection = sel; state.inspectorTab = .material }
            }
            Button(loc("キーフレームを挿入")) { state.selection = sel; state.insertKeyframe() }
            if sel != .camera {
                Divider()
                Button(loc("複製")) { state.selection = sel; state.duplicateSelected() }
                Button(loc("削除"), role: .destructive) { state.selection = sel; state.deleteSelected() }
            }
        }
    }

    private func objectIcon(_ type: String) -> String {
        switch type {
        case "sphere":   return "circle.fill"
        case "box":      return "cube"
        case "plane":    return "square.grid.3x3"
        case "cylinder": return "cylinder"
        case "cone":     return "cone"
        case "torus":    return "circle.dashed"
        default:         return "questionmark.square"
        }
    }

    private func lightIcon(_ type: String) -> String {
        switch type {
        case "point":       return "lightbulb"
        case "directional": return "sun.max"
        case "spot":        return "flashlight.on.fill"
        case "area":        return "rectangle.fill"
        case "ambient":     return "sparkles"
        default:            return "lightbulb"
        }
    }
}
