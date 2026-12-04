import SwiftUI
import UniformTypeIdentifiers

// =====================================================================
// GLTFTimelineView.swift — glTF エディタのタイムライン (シーンエディタと同じ操作)
// ---------------------------------------------------------------------
//   ┌ 再生 / 時刻 / キー挿入・削除 / オートキー / アニメーションの選択 / 長さ ┐
//   │ ノード名   0s    1s    2s ...                                        │
//   │ 車体       ◆           ◆        ← 1 行 = 1 ノード (位置・回転・拡大のキー) │
//   └──────────────────────────────────────────────────────────────────┘
//   ・目盛り / 空白のドラッグ … 現在時刻を動かす (3D ビューもそのポーズに)
//   ・◆ クリック = その時刻へ / ◆ ドラッグ = キーを動かす / ◆ 右クリック = 削除
// =====================================================================

struct GLTFTimelineView: View {
    @ObservedObject var state: GLTFEditorState
    private let nameWidth: CGFloat = 150
    private let rowHeight: CGFloat = 24
    @State private var dragNode: Int?
    @State private var dragLast: Double = 0

    var body: some View {
        VStack(spacing: 0) {
            controlBar
            Divider()
            tracksArea
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    // MARK: コントロールバー
    private var controlBar: some View {
        HStack(spacing: 8) {
            Button { state.stopPlay(); state.currentTime = 0 } label: { Image(systemName: "backward.end.fill") }
                .help(loc("先頭へ"))
            Button { state.jumpKey(forward: false) } label: { Image(systemName: "chevron.left.2") }
                .help(loc("前のキーへ"))
            Button { state.togglePlay() } label: { Image(systemName: state.isPlaying ? "pause.fill" : "play.fill") }
                .help(state.isPlaying ? loc("停止") : loc("再生 (ループ)"))
            Button { state.jumpKey(forward: true) } label: { Image(systemName: "chevron.right.2") }
                .help(loc("次のキーへ"))

            Text(loc("時刻")).font(.caption).foregroundStyle(.secondary)
            TextField("", value: Binding(get: { state.currentTime },
                                         set: { state.stopPlay(); state.currentTime = min(max(0, $0), state.animDuration) }),
                      format: .number.precision(.fractionLength(2)))
                .frame(width: 56).textFieldStyle(.roundedBorder)
            Text(loc("長さ")).font(.caption).foregroundStyle(.secondary)
            TextField("", value: Binding(get: { state.animDuration },
                                         set: { state.animDuration = max(0.1, $0); state.clipEdited = true }),
                      format: .number.precision(.fractionLength(1)))
                .frame(width: 44).textFieldStyle(.roundedBorder)
            Text(loc("秒 \(Int(state.animFPS))fps")).font(.caption).foregroundStyle(.secondary)

            Divider().frame(height: 16)
            Button { if let n = state.selection { state.insertKey(node: n) } } label: {
                Label(loc("キー挿入"), systemImage: "diamond.fill")
            }
            .disabled(state.selection == nil)
            .help(loc("選択中のノードの位置・回転・拡大を、現在時刻のキーにする (I)"))
            Button { if let n = state.selection { state.deleteKey(node: n, at: state.currentTime) } } label: {
                Label(loc("キー削除"), systemImage: "diamond")
            }
            .disabled(state.selection.map { !state.hasKey(node: $0, at: state.currentTime) } ?? true)
            Toggle(loc("オートキー"), isOn: $state.autoKey).toggleStyle(.checkbox)
                .help(loc("ノードを動かすと、現在時刻にキーを自動で打つ"))

            Spacer()
            animationPicker
            fileMenu
        }
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    /// 文書内のアニメーションの選択 (glTF は複数の動きを持てる: 歩く / 走る など)
    private var animationPicker: some View {
        let names = state.animationNames
        return Menu {
            ForEach(Array(names.enumerated()), id: \.offset) { k, n in
                Button { state.selectAnimation(k) } label: {
                    if k == state.animationIndex { Label(n, systemImage: "checkmark") } else { Text(n) }
                }
            }
            Divider()
            Button(loc("新しいアニメーション")) { state.newAnimation() }
        } label: {
            Text(state.animationIndex < names.count ? names[state.animationIndex]
                                                    : (state.clip.name.isEmpty ? loc("新しいアニメーション") : state.clip.name))
                .font(.caption)
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help(loc("編集する glTF アニメーション"))
    }

    private var fileMenu: some View {
        Menu {
            Button(loc("動きを読み込む… (.anim.json / .glb / .gltf)")) {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = AnimationFileTypes.all
                if panel.runModal() == .OK, let url = panel.url { state.importAnimation(url: url) }
            }
            Button(loc("動きを保存… (JSON 式 / glTF 式)")) {
                let base = state.fileURL?.deletingPathExtension().lastPathComponent ?? "motion"
                if let url = AnimationFileTypes.askSaveURL(defaultName: base) { state.exportAnimation(url: url) }
            }
            .disabled(state.clip.isEmpty)
            Divider()
            Menu(loc("カメラワークを自動生成")) {
                ForEach(CameraWork.allCases) { w in
                    Button { state.generateCameraWork(w) } label: { Label(w.localizedName, systemImage: w.icon) }
                }
            }
            if let n = state.selection, state.animatedNodes.contains(n) {
                Divider()
                Button(loc("選択中のノードの動きを消す")) { state.clearAnimation(node: n) }
            }
        } label: {
            Label(loc("動き"), systemImage: "film")
        }
        .menuStyle(.borderlessButton).fixedSize()
    }

    // MARK: 本体
    private var rows: [Int] {
        var r = state.animatedNodes
        if let s = state.selection, !r.contains(s) { r.append(s) }
        return r
    }

    private var tracksArea: some View {
        let rows = self.rows
        return GeometryReader { geo in
            let width = max(10, geo.size.width - nameWidth - 16)
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    ruler(width: width)
                    ForEach(rows, id: \.self) { n in row(n, width: width) }
                    if rows.isEmpty {
                        Text(loc("ノードを選び、位置・回転・拡大を決めて「キー挿入」(I)。時刻を変えて動かし、もう一度キーを打つと動きになります。"))
                            .font(.caption).foregroundStyle(.secondary).padding(16)
                    }
                }
                .overlay(alignment: .topLeading) {
                    Rectangle().fill(Color.red).frame(width: 1.5)
                        .offset(x: nameWidth + timeToX(state.currentTime, width))
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func timeToX(_ t: Double, _ width: CGFloat) -> CGFloat { CGFloat(t / max(state.animDuration, 0.001)) * width }
    private func xToTime(_ x: CGFloat, _ width: CGFloat) -> Double {
        let t = min(max(0, Double(x / width) * state.animDuration), state.animDuration)
        return (t * state.animFPS).rounded() / state.animFPS
    }

    private func ruler(width: CGFloat) -> some View {
        let d = state.animDuration
        let step = d > 20 ? 5.0 : (d > 8 ? 2.0 : (d > 3 ? 1.0 : 0.5))
        let marks = Array(stride(from: 0.0, through: d, by: step))
        return HStack(spacing: 0) {
            Text("").frame(width: nameWidth)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.secondary.opacity(0.12))
                ForEach(marks, id: \.self) { m in
                    VStack(spacing: 0) {
                        Rectangle().fill(Color.secondary).frame(width: 1, height: 6)
                        Text("\(m, specifier: "%g")s").font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                    .offset(x: timeToX(m, width))
                }
            }
            .frame(width: width, height: 22)
            .coordinateSpace(name: "gruler")
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("gruler")).onChanged { v in
                state.stopPlay()
                state.currentTime = xToTime(v.location.x, width)
            })
        }
    }

    private func row(_ n: Int, width: CGFloat) -> some View {
        let selected = state.selection == n
        let space = "gtrack-\(n)"
        let name = state.doc.map { $0.nodes.indices.contains(n) ? $0.nodeName(n) : "?" } ?? "?"
        return HStack(spacing: 0) {
            Text(name).font(.caption).lineLimit(1)
                .frame(width: nameWidth, alignment: .leading).padding(.leading, 8)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(height: rowHeight)
                .background(selected ? Color.accentColor : Color.clear)
                .contentShape(Rectangle())
                .onTapGesture { state.select(n) }
            ZStack(alignment: .topLeading) {
                Rectangle().fill(selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.05))
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(space)).onChanged { v in
                        state.stopPlay()
                        if state.selection != n { state.select(n) }
                        state.currentTime = xToTime(v.location.x, width)
                    })
                ForEach(state.keyTimes(node: n), id: \.self) { t in diamond(n, t, width, space) }
            }
            .frame(width: width, height: rowHeight)
            .coordinateSpace(name: space)
            .contextMenu {
                Button(loc("現在時刻にキーを挿入")) { state.insertKey(node: n) }
                Button(loc("このノードの動きを消す"), role: .destructive) { state.clearAnimation(node: n) }
            }
        }
        .overlay(Divider(), alignment: .bottom)
    }

    private func diamond(_ n: Int, _ t: Double, _ width: CGFloat, _ space: String) -> some View {
        let isNow = abs(t - state.currentTime) < 1e-4
        return Image(systemName: "diamond.fill")
            .font(.system(size: 12))
            .foregroundStyle(isNow ? Color.orange : Color.yellow)
            .shadow(color: .black.opacity(0.5), radius: 0.5)
            .frame(width: 16, height: rowHeight)
            .contentShape(Rectangle())
            .offset(x: timeToX(t, width) - 8)
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named(space))
                .onChanged { v in
                    if dragNode == nil { dragNode = n; dragLast = t; state.select(n) }
                    let nt = xToTime(v.location.x, width)
                    if abs(nt - dragLast) > 1e-6, !state.hasKey(node: n, at: nt) {
                        state.moveKey(node: n, from: dragLast, to: nt)
                        dragLast = nt
                        state.currentTime = nt
                    }
                }
                .onEnded { _ in dragNode = nil })
            .onTapGesture { state.stopPlay(); state.select(n); state.currentTime = t }
            .contextMenu {
                Button(loc("このキーを削除"), role: .destructive) { state.deleteKey(node: n, at: t) }
            }
    }
}
