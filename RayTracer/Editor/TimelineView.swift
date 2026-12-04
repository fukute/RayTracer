import SwiftUI

// =====================================================================
// TimelineView.swift
// ---------------------------------------------------------------------
// アニメーション編集画面 (Blender の Timeline / Dope Sheet、Unity の Animation ウィンドウ相当)。
//
//   ┌ 再生ボタン / 現在時刻 / キー操作 / 補間方法 ────────────────┐
//   │ 名前      0s    1s    2s    3s ...   ← 目盛り (ルーラー)      │
//   │ 球 1      ◆           ◆                ← 1行 = 1つの要素      │
//   │ カメラ    ◆     ◆                      │ ← 赤い線 = 現在時刻  │
//   └────────────────────────────────────────────────────────────────┘
//
// 操作:
//   ・目盛りや空白をクリック/ドラッグ … 現在時刻を動かす (スクラブ)。
//     3Dビューの物体もその時刻の位置に動いて見える
//   ・◆ をクリック … その要素を選択して、その時刻へジャンプ
//   ・◆ をドラッグ … キーの時刻を動かす (フレーム単位にスナップ)
//   ・◆ を右クリック … キーを削除
//
// 【学習ポイント】
//   時刻 ⇔ 横座標 の変換 (x = t / 長さ × 幅) と、その逆変換 (t = x / 幅 × 長さ) が
//   UI 全体の要です。 timeToX / xToTime の2つの関数にまとめています。
// =====================================================================

struct TimelineView: View {
    @ObservedObject var state: EditorState

    /// 左の名前欄の幅
    private let nameWidth: CGFloat = 130
    /// 1行の高さ
    private let rowHeight: CGFloat = 24

    /// キードラッグ中の状態 (どの要素の、いま何秒のキーを掴んでいるか)
    @State private var dragSel: Selection?
    @State private var dragLast: Double = 0

    var body: some View {
        VStack(spacing: 0) {
            controlBar
            Divider()
            tracksArea
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    // -----------------------------------------------------------------
    // 上部のコントロールバー
    // -----------------------------------------------------------------
    private var controlBar: some View {
        HStack(spacing: 10) {
            // 先頭へ / 再生・停止 / 末尾へ
            Button { state.stopPlay(); state.currentTime = 0 } label: { Image(systemName: "backward.end.fill") }
                .help(loc("先頭へ"))
            Button { state.togglePlay() } label: {
                Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
            }
            .help(state.isPlaying ? loc("停止") : loc("再生 (ループ)"))
            Button { state.stopPlay(); state.currentTime = state.duration } label: { Image(systemName: "forward.end.fill") }
                .help(loc("末尾へ"))

            Divider().frame(height: 16)

            // 現在時刻の数値入力
            Text(loc("時刻")).font(.caption).foregroundStyle(.secondary)
            TextField("", value: timeBinding, format: .number.precision(.fractionLength(2)))
                .frame(width: 60).textFieldStyle(.roundedBorder)
            Text(loc("/ \(state.duration, specifier: "%.1f") 秒  (\(Int(state.fps)) fps)"))
                .font(.caption).foregroundStyle(.secondary)

            Divider().frame(height: 16)

            // キー操作 (選択中の要素に対して)
            Button { state.insertKeyframe() } label: { Label(loc("キー挿入"), systemImage: "diamond.fill") }
                .disabled(state.selection == .none)
                .help(loc("選択中の要素に、現在時刻でキーを打つ (I)"))
            Button { state.deleteKeyframe() } label: { Label(loc("キー削除"), systemImage: "diamond") }
                .disabled(!state.hasKeyframe())
                .help(loc("現在時刻のキーを削除"))

            // 補間方法 (オブジェクトとカメラのみ)
            if case .object = state.selection { interpolationMenu }
            if state.selection == .camera { interpolationMenu }

            Spacer()
            Toggle(loc("スナップ"), isOn: $state.snapToFrame)
                .toggleStyle(.checkbox).font(.caption)
                .help(loc("キーの移動・時刻の指定を1フレーム単位にそろえる"))
        }
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    private var interpolationMenu: some View {
        Picker(loc("補間"), selection: Binding(
            get: { ["linear", "catmullrom"].contains(state.interpolationName(state.selection))
                       ? state.interpolationName(state.selection) : "smooth" },
            set: { state.setInterpolation(state.selection, $0) })
        ) {
            Text(loc("なめらか (各キーで減速)")).tag("smooth")
            Text(loc("一定速度")).tag("linear")
            Text(loc("曲線 (キーを通って止まらない)")).tag("catmullrom")
        }
        .pickerStyle(.menu).frame(width: 130)
        .help(loc("キーとキーの間の動き方"))
    }

    /// 時刻欄用: 0〜長さ の範囲にそろえる
    private var timeBinding: Binding<Double> {
        Binding(get: { state.currentTime },
                set: { state.stopPlay(); state.currentTime = min(max(0, $0), state.duration) })
    }

    // -----------------------------------------------------------------
    // 本体: ルーラー + 各行
    // -----------------------------------------------------------------
    private var tracksArea: some View {
        let tracks = state.timelineTracks()
        return GeometryReader { geo in
            let width = max(10, geo.size.width - nameWidth - 16)   // 目盛り領域の幅
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    ruler(width: width)
                    ForEach(tracks) { track in
                        trackRow(track, width: width)
                    }
                    if tracks.isEmpty {
                        Text(loc("3Dビューで要素を選ぶと、ここに行が出ます。「キー挿入」で最初のキーを打つとアニメーションが始まります。"))
                            .font(.caption).foregroundStyle(.secondary).padding(16)
                    }
                }
                // 現在時刻の赤い縦線 (全行を貫く)
                .overlay(alignment: .topLeading) {
                    Rectangle().fill(Color.red).frame(width: 1.5)
                        .offset(x: nameWidth + timeToX(state.currentTime, width))
                        .allowsHitTesting(false)
                }
            }
        }
    }

    // MARK: 座標変換

    /// 時刻(秒) → 目盛り領域内の x 座標
    private func timeToX(_ t: Double, _ width: CGFloat) -> CGFloat {
        CGFloat(t / state.duration) * width
    }
    /// x 座標 → 時刻(秒)。スナップ ON ならフレーム単位に丸める
    private func xToTime(_ x: CGFloat, _ width: CGFloat) -> Double {
        var t = Double(x / width) * state.duration
        t = min(max(0, t), state.duration)
        if state.snapToFrame { t = (t * state.fps).rounded() / state.fps }
        return t
    }

    // MARK: ルーラー (秒の目盛り)

    private func ruler(width: CGFloat) -> some View {
        let step = state.duration > 20 ? 5.0 : (state.duration > 8 ? 2.0 : 1.0)   // 目盛りの間隔
        let marks = Array(stride(from: 0.0, through: state.duration, by: step))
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
            .coordinateSpace(name: "ruler")
            // ルーラーのドラッグ = 現在時刻のスクラブ
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("ruler")).onChanged { v in
                state.stopPlay()
                state.currentTime = xToTime(v.location.x, width)
            })
        }
    }

    // MARK: 1行 (1つの要素のキー列)

    private func trackRow(_ track: TimelineTrack, width: CGFloat) -> some View {
        let selected = state.selection == track.selection
        let space = "track-\(track.id)"
        return HStack(spacing: 0) {
            // 名前欄 (クリックで選択)
            Text(track.name).font(.caption).lineLimit(1)
                .frame(width: nameWidth, alignment: .leading).padding(.leading, 8)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(height: rowHeight)
                .background(selected ? Color.accentColor : Color.clear)
                .contentShape(Rectangle())
                .onTapGesture { state.selection = track.selection }

            // キー領域
            ZStack(alignment: .topLeading) {
                Rectangle().fill(selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.05))
                    .contentShape(Rectangle())
                    // 空白のクリック/ドラッグ = 時刻スクラブ + その行を選択
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(space)).onChanged { v in
                        state.stopPlay()
                        state.selection = track.selection
                        state.currentTime = xToTime(v.location.x, width)
                    })

                ForEach(Array(track.times.enumerated()), id: \.offset) { _, t in
                    keyDiamond(track: track, time: t, width: width, space: space)
                }
            }
            .frame(width: width, height: rowHeight)
            .coordinateSpace(name: space)
            .contextMenu {
                Button(loc("現在時刻にキーを挿入")) {
                    state.recordUndo(); state.addKey(track.selection, at: state.currentTime)
                }
            }
        }
        .overlay(Divider(), alignment: .bottom)
    }

    /// ◆ 1個。掴んで動かせる。
    private func keyDiamond(track: TimelineTrack, time: Double, width: CGFloat, space: String) -> some View {
        let isNow = abs(time - state.currentTime) < EditorState.keyEpsilon
        return Image(systemName: "diamond.fill")
            .font(.system(size: 12))
            .foregroundStyle(isNow ? Color.orange : Color.yellow)
            .shadow(color: .black.opacity(0.5), radius: 0.5)
            .frame(width: 16, height: rowHeight)
            .contentShape(Rectangle())
            .offset(x: timeToX(time, width) - 8)
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named(space))
                .onChanged { v in
                    if dragSel == nil {                       // ドラッグ開始時に1回だけ Undo を保存
                        state.recordUndo()
                        dragSel = track.selection
                        dragLast = time
                        state.selection = track.selection
                    }
                    let newT = xToTime(v.location.x, width)
                    if abs(newT - dragLast) > 1e-6 {
                        state.moveKey(track.selection, from: dragLast, to: newT)
                        dragLast = newT
                        state.currentTime = newT
                    }
                }
                .onEnded { _ in dragSel = nil })
            // クリック = その時刻へジャンプ
            .onTapGesture {
                state.stopPlay()
                state.selection = track.selection
                state.currentTime = time
            }
            .contextMenu {
                Button(loc("このキーを削除"), role: .destructive) {
                    state.recordUndo(); state.removeKey(track.selection, at: time)
                }
            }
    }
}
