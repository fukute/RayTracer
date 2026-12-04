import Foundation
import SwiftUI
import simd

// =====================================================================
// GLTFAnimationEditing.swift — glTF エディタのアニメーション (タイムライン) の処理
// ---------------------------------------------------------------------
// 【しくみ】
//   glTF の動きは animations[k] に「ノード × (位置 / 回転 / 拡大) × キーの列」で入っています。
//   エディタでは、それを AnimClip (シーンエディタと共通の形) に読み込んで編集し、
//   保存・レンダリングへ送るときに glTF の animations[k] へ書き戻します。
//
//   ・現在時刻を動かす   … 動くノードの TRS を、その時刻の値にして表示 (ポーズ)
//   ・キー挿入 (I)       … 選択中のノードの今の TRS を、現在時刻のキーとして記録
//   ・オートキー         … ノードを動かすたびに自動でキーを打つ
//   ・回転は glTF と同じクォータニオンで持つので、そのまま書き戻せます
// =====================================================================

extension GLTFEditorState {

    /// 文書に入っているアニメーションの名前
    var animationNames: [String] {
        (doc?.array("animations") ?? []).enumerated().map { ($0.element["name"] as? String) ?? "Animation \($0.offset)" }
    }

    // MARK: - 読み込み・書き戻し
    /// glTF の animations[animationIndex] をタイムラインに読み込む
    func loadClipFromDoc() {
        stopPlay()
        guard let d = doc else { clip = AnimClip(); return }
        var c = AnimClip.from(gltf: d, index: animationIndex)
        c.fps = animFPS
        clip = c
        animDuration = c.lastKeyTime > 0 ? c.lastKeyTime : 4
        clipEdited = false
        currentTime = 0
        applyPose()
    }

    /// 編集した動きを glTF の animations[animationIndex] に書き戻す (編集していなければ何もしない)
    func commitClipToDoc() {
        guard clipEdited, let d = doc else { return }
        // キーを打った後にノード名を変えた場合も見つかるよう、名前を今の名前にそろえる
        var c = clip
        for k in c.tracks.indices {
            if let i = c.tracks[k].target.index, d.nodes.indices.contains(i) { c.tracks[k].target.name = d.nodeName(i) }
        }
        c.fps = animFPS
        c.duration = animDuration
        if c.name == "Animation", let n = d.array("animations").indices.contains(animationIndex) ? animationNames[animationIndex] : nil {
            c.name = n
        }
        let had = d.array("animations").count
        c.write(to: d, replace: animationIndex < had ? animationIndex : nil)
        clip = c
        clipEdited = false
        if animationIndex >= d.array("animations").count { animationIndex = max(0, d.array("animations").count - 1) }
    }

    /// 編集するアニメーションを切り替える (今の編集は先に書き戻す)
    func selectAnimation(_ k: Int) {
        guard k != animationIndex else { return }
        recordUndo()
        commitClipToDoc()
        animationIndex = k
        loadClipFromDoc()
        revision += 1
    }

    /// 新しいアニメーションを作って、それを編集する
    func newAnimation() {
        guard let d = doc else { return }
        recordUndo()
        commitClipToDoc()
        animationIndex = d.array("animations").count     // まだ無い番号 → 保存時に追加される
        clip = AnimClip()
        clip.name = "Animation \(animationIndex + 1)"
        animDuration = 4
        clipEdited = true
        currentTime = 0
        message = loc("新しいアニメーションを作りました。ノードを選んで「キー挿入」(I) で動きを付けます。")
    }

    // MARK: - ポーズ
    /// 現在時刻のポーズを表示する (動くノードの TRS をその時刻の値にする)
    func applyPose() {
        guard let d = doc, !clip.isEmpty else { return }
        for target in clip.targets {
            guard let i = target.index, d.nodes.indices.contains(i) else { continue }
            var trs = d.trs(i)
            if let v = clip.track(target, .translation)?.sample(currentTime), v.count >= 3 { trs.t = SIMD3(v[0], v[1], v[2]) }
            if let v = clip.track(target, .rotation)?.sample(currentTime), v.count == 4 {
                trs.r = simd_quatd(ix: v[0], iy: v[1], iz: v[2], r: v[3])
            }
            if let v = clip.track(target, .scale)?.sample(currentTime), v.count >= 3 { trs.s = SIMD3(v[0], v[1], v[2]) }
            d.setTRS(i, trs)
            builder.updateTransform(i, doc: d)
        }
        revision += 1
    }

    // MARK: - キー
    private func target(_ node: Int) -> AnimTarget? {
        guard let d = doc, d.nodes.indices.contains(node) else { return nil }
        // 同じノード番号の対象があればそれを使う (名前が変わっていても同じノード)
        if let t = clip.targets.first(where: { $0.index == node }) { return t }
        return AnimTarget(kind: .node, name: d.nodeName(node), index: node)
    }

    /// ノードのキーの時刻 (位置・回転・拡大のどれかにキーがある時刻)
    func keyTimes(node: Int) -> [Double] {
        guard let t = clip.targets.first(where: { $0.index == node }) else { return [] }
        var s = Set<Double>()
        for tr in clip.tracks where tr.target == t { tr.times.forEach { s.insert($0) } }
        return s.sorted()
    }

    /// 動きのあるノードの番号
    var animatedNodes: [Int] { clip.targets.compactMap { $0.index } }

    func hasKey(node: Int, at t: Double) -> Bool { keyTimes(node: node).contains { abs($0 - t) < 1e-4 } }

    /// 選択中のノードの今の TRS を、現在時刻のキーとして記録する
    func insertKey(node: Int, recordingUndo: Bool = true) {
        guard let d = doc, let tg = target(node) else { return }
        if recordingUndo { recordUndo() }
        let trs = d.trs(node)
        let t = (currentTime * animFPS).rounded() / animFPS          // フレームにそろえる
        var q = trs.r.normalized
        // 前のキーと符号をそろえる (q と -q は同じ回転。そろえないと遠回りに補間される)
        if let prev = clip.track(tg, .rotation)?.sample(t), prev.count == 4,
           simd_dot(q.vector, SIMD4(prev[0], prev[1], prev[2], prev[3])) < 0 {
            q = simd_quatd(vector: -q.vector)
        }
        upsert(tg, .translation, t, [trs.t.x, trs.t.y, trs.t.z])
        upsert(tg, .rotation, t, [q.imag.x, q.imag.y, q.imag.z, q.real])
        upsert(tg, .scale, t, [trs.s.x, trs.s.y, trs.s.z])
        clipEdited = true
        isDirty = true
        if t > animDuration { animDuration = t }
        revision += 1
    }

    private func upsert(_ tg: AnimTarget, _ path: AnimPath, _ t: Double, _ v: [Double]) {
        if let k = clip.tracks.firstIndex(where: { $0.target == tg && $0.path == path }) {
            var tr = clip.tracks[k]
            if let j = tr.times.firstIndex(where: { abs($0 - t) < 1e-4 }) {
                tr.values[j] = v
            } else {
                let j = tr.times.firstIndex(where: { $0 > t }) ?? tr.times.count
                tr.times.insert(t, at: j); tr.values.insert(v, at: j)
            }
            clip.tracks[k] = tr
        } else {
            clip.tracks.append(AnimTrack(target: tg, path: path, interpolation: .linear, times: [t], values: [v]))
        }
    }

    /// ノードの、時刻 t のキーを削除する
    func deleteKey(node: Int, at t: Double) {
        guard let tg = clip.targets.first(where: { $0.index == node }) else { return }
        recordUndo()
        for k in clip.tracks.indices where clip.tracks[k].target == tg {
            if let j = clip.tracks[k].times.firstIndex(where: { abs($0 - t) < 1e-4 }) {
                clip.tracks[k].times.remove(at: j); clip.tracks[k].values.remove(at: j)
            }
        }
        clip.tracks.removeAll { $0.times.isEmpty }
        clipEdited = true; isDirty = true
        applyPose()
    }

    /// ノードの時刻 from のキーを、時刻 to へ動かす (ドラッグ中は 1 回の「元に戻す」にまとめる)
    func moveKey(node: Int, from: Double, to: Double) {
        guard let tg = clip.targets.first(where: { $0.index == node }) else { return }
        let to = max(0, (to * animFPS).rounded() / animFPS)
        guard abs(to - from) > 1e-6, !hasKey(node: node, at: to) else { return }
        recordUndo(coalescing: "moveKey\(node)")
        for k in clip.tracks.indices where clip.tracks[k].target == tg {
            var tr = clip.tracks[k]
            guard let j = tr.times.firstIndex(where: { abs($0 - from) < 1e-4 }) else { continue }
            let v = tr.values.remove(at: j); tr.times.remove(at: j)
            let n = tr.times.firstIndex(where: { $0 > to }) ?? tr.times.count
            tr.times.insert(to, at: n); tr.values.insert(v, at: n)
            clip.tracks[k] = tr
        }
        if to > animDuration { animDuration = to }
        clipEdited = true; isDirty = true
        applyPose()
    }

    /// ノードの動きをすべて消す
    func clearAnimation(node: Int) {
        guard let tg = clip.targets.first(where: { $0.index == node }) else { return }
        recordUndo()
        clip.tracks.removeAll { $0.target == tg }
        clipEdited = true; isDirty = true
        revision += 1
    }

    /// 前 / 次のキーへ移動 (選択中のノード。無ければ全体)
    func jumpKey(forward: Bool) {
        let times = selection.map { keyTimes(node: $0) } ?? Array(Set(clip.tracks.flatMap { $0.times })).sorted()
        let t = forward ? times.first { $0 > currentTime + 1e-4 } : times.last { $0 < currentTime - 1e-4 }
        if let t = t { currentTime = t }
    }

    // MARK: - 再生
    func togglePlay() {
        if isPlaying { stopPlay(); return }
        isPlaying = true
        let interval = 1.0 / max(animFPS, 1)
        playTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                var t = self.currentTime + interval
                if t > self.animDuration { t = 0 }                 // ループ再生
                self.currentTime = t
            }
        }
    }

    func stopPlay() {
        playTimer?.invalidate()
        playTimer = nil
        isPlaying = false
    }

    // MARK: - カメラワークの自動生成 (シーンエディタ・メイン画面と同じ動き)
    /// カメラ (無ければ追加) と物体に、一周・回転・ダイナミックなどの動きを付ける
    func generateCameraWork(_ work: CameraWork) {
        guard let d = doc else { return }
        stopPlay()
        recordUndo()
        let nodes = d.nodes
        func int(_ a: Any?) -> Int? { GLTFDocument.int(a) }

        // 1) 形全体の範囲 (accessor の min / max の 8 隅をワールド座標へ)
        var lo = SIMD3<Double>(repeating: .infinity), hi = SIMD3<Double>(repeating: -.infinity)
        let accs = d.array("accessors")
        for i in nodes.indices where !hidden.contains(i) {
            guard let mi = int(nodes[i]["mesh"]), d.meshes.indices.contains(mi) else { continue }
            let w = d.worldMatrix(i)
            for p in GLTFDocument.dicts(d.meshes[mi]["primitives"]) {
                guard let attrs = GLTFDocument.dict(p["attributes"]), let ai = int(attrs["POSITION"]),
                      accs.indices.contains(ai), let mn = GLTFDocument.dbls(accs[ai]["min"]), let mx = GLTFDocument.dbls(accs[ai]["max"]),
                      mn.count == 3, mx.count == 3 else { continue }
                for k in 0..<8 {
                    let c = SIMD4<Double>(k & 1 == 0 ? mn[0] : mx[0], k & 2 == 0 ? mn[1] : mx[1], k & 4 == 0 ? mn[2] : mx[2], 1)
                    let q = w * c
                    lo = simd_min(lo, SIMD3(q.x, q.y, q.z)); hi = simd_max(hi, SIMD3(q.x, q.y, q.z))
                }
            }
        }
        if lo.x > hi.x { lo = SIMD3(-1, -1, -1); hi = SIMD3(1, 1, 1) }
        let center = (lo + hi) / 2
        let radius = max(simd_length(hi - lo) / 2, 0.1)
        if clip.isEmpty { animDuration = 6 }
        let dur = animDuration
        var parts: [String] = []

        // 2) カメラ: 無ければ斜め上から見るカメラを追加
        if work.movesCamera {
            var cam = nodes.indices.first { int(nodes[$0]["camera"]) != nil }
            if cam == nil {
                let eye = center + SIMD3(0.8, 0.5, 1.1) * radius * 1.9
                cam = d.addCamera(eye: eye, target: center, yfovDegrees: 40)
                rebuild()
            }
            if let ci = cam {
                let w = d.worldMatrix(ci)
                let eye = SIMD3(w.columns.3.x, w.columns.3.y, w.columns.3.z)
                let keys = CameraWork.cameraPath(work, eye: eye, center: center, floorY: lo.y, duration: dur)
                // 親があるカメラは、親の座標に直してからキーにする
                let pw = d.parent(of: ci).map { d.worldMatrix($0) } ?? matrix_identity_double4x4
                let inv = pw.inverse
                let invRot = simd_quatd(simd_double3x3(SIMD3(inv.columns.0.x, inv.columns.0.y, inv.columns.0.z),
                                                       SIMD3(inv.columns.1.x, inv.columns.1.y, inv.columns.1.z),
                                                       SIMD3(inv.columns.2.x, inv.columns.2.y, inv.columns.2.z))).normalized
                let tg = AnimTarget(kind: .node, name: d.nodeName(ci), index: ci)
                clip.tracks.removeAll { $0.target.index == ci }
                var prev: simd_quatd? = nil
                var pos: [[Double]] = [], rot: [[Double]] = []
                for k in keys {
                    let p4 = inv * SIMD4(k.position.x, k.position.y, k.position.z, 1)
                    var q = (invRot * GLTFDocument.lookRotation(forward: k.target - k.position, up: k.up)).normalized
                    if let pq = prev, simd_dot(pq.vector, q.vector) < 0 { q = simd_quatd(vector: -q.vector) }
                    prev = q
                    pos.append([p4.x, p4.y, p4.z]); rot.append([q.imag.x, q.imag.y, q.imag.z, q.real])
                }
                let times = keys.map { $0.time }
                clip.tracks.append(AnimTrack(target: tg, path: .translation, interpolation: .linear, times: times, values: pos))
                clip.tracks.append(AnimTrack(target: tg, path: .rotation, interpolation: .linear, times: times, values: rot))
                parts.append(loc("カメラ「\(d.nodeName(ci))」: \(work.localizedName)"))
            }
        }

        // 3) 物体の回転: カメラ・光源を含まない、形のある一番上のノードを Y 軸まわりに 1 回転
        if work.spinsObjects {
            let ns = d.nodes                                   // カメラを追加した後の最新の一覧
            let camNodes = Set(ns.indices.filter { int(ns[$0]["camera"]) != nil || GLTFDocument.dict(ns[$0]["extensions"]) != nil })
            func subtree(_ i: Int, _ depth: Int = 0) -> [Int] {
                guard depth < 64 else { return [i] }
                return [i] + d.children(i).flatMap { subtree($0, depth + 1) }
            }
            func spinTargets(_ i: Int, _ depth: Int = 0) -> [Int] {
                let sub = subtree(i)
                guard sub.contains(where: { ns.indices.contains($0) && int(ns[$0]["mesh"]) != nil }), depth < 64 else { return [] }
                if sub.contains(where: { camNodes.contains($0) }) {
                    return camNodes.contains(i) ? [] : d.children(i).flatMap { spinTargets($0, depth + 1) }
                }
                return [i]
            }
            let targets = d.rootNodes.flatMap { spinTargets($0) }.filter { !hidden.contains($0) }
            for i in targets {
                let base = d.trs(i).r.normalized
                let tg = AnimTarget(kind: .node, name: d.nodeName(i), index: i)
                clip.tracks.removeAll { $0.target.index == i && $0.path == .rotation }
                var prev: simd_quatd? = nil
                var vals: [[Double]] = []
                for k in 0...24 {
                    var q = (simd_quatd(angle: 2 * .pi * Double(k) / 24, axis: SIMD3(0, 1, 0)) * base).normalized
                    if let pq = prev, simd_dot(pq.vector, q.vector) < 0 { q = simd_quatd(vector: -q.vector) }
                    prev = q
                    vals.append([q.imag.x, q.imag.y, q.imag.z, q.real])
                }
                // 位置・拡大のキーが無いと「どのノードの行か」が分かりにくいので、今の値も 0 秒と最後に置く
                let trs = d.trs(i)
                if clip.track(tg, .translation) == nil {
                    clip.tracks.append(AnimTrack(target: tg, path: .translation, interpolation: .linear, times: [0, dur],
                                                 values: [[trs.t.x, trs.t.y, trs.t.z], [trs.t.x, trs.t.y, trs.t.z]]))
                }
                clip.tracks.append(AnimTrack(target: tg, path: .rotation, interpolation: .linear,
                                             times: (0...24).map { dur * Double($0) / 24 }, values: vals))
            }
            parts.append(loc("物体 \(targets.count) 個が回転"))
        }
        clipEdited = true
        isDirty = true
        currentTime = 0
        applyPose()
        message = loc("動きを自動生成しました: ") + parts.joined(separator: " / ") + String(format: loc(" (%.0f 秒)。タイムラインで直せます (⌘Z で戻せます)"), dur)
    }

    // MARK: - 動きだけのファイル (JSON 式 / glTF 式)
    /// 動きのファイルを読み込み、同じ名前のノードに付ける (今編集しているアニメーションを置き換え)
    func importAnimation(url: URL) {
        guard let d = doc else { return }
        do {
            var c = try AnimationFile.load(url)
            // JSON シーン由来のクリップは対象の種類が object / camera / light。名前でノードを探すので node として扱う
            let rotated = Set(c.tracks.filter { $0.path == .rotation }.map { $0.target })
            c.tracks.removeAll { $0.path == .eulerRotation && rotated.contains($0.target) }
            for k in c.tracks.indices where c.tracks[k].target.kind == .object {
                c.tracks[k].target.kind = .node; c.tracks[k].target.index = nil
            }
            recordUndo()
            stopPlay()
            let had = d.array("animations").count
            let r = c.write(to: d, replace: animationIndex < had ? animationIndex : nil)
            if animationIndex >= d.array("animations").count { animationIndex = max(0, d.array("animations").count - 1) }
            loadClipFromDoc()
            isDirty = true
            rebuild()
            message = loc("動きを読み込みました: \(url.lastPathComponent) — \(r.applied) 個のノードに付けました")
                + (r.missing.isEmpty ? "" : loc(" / 見つからない名前: \(r.missing.joined(separator: ", "))"))
        } catch {
            message = loc("動きの読み込みエラー: \(error.localizedDescription)")
        }
    }

    /// 今の動きだけを保存する (.anim.json = JSON 式 / .glb, .gltf = glTF 式)
    func exportAnimation(url: URL) {
        guard let d = doc else { return }
        var c = clip
        guard !c.isEmpty else { message = loc("保存する動きがありません"); return }
        for k in c.tracks.indices {
            if let i = c.tracks[k].target.index, d.nodes.indices.contains(i) { c.tracks[k].target.name = d.nodeName(i) }
        }
        c.fps = animFPS
        c.duration = animDuration
        do {
            try AnimationFile.save(c, to: url)
            message = loc("動きを保存しました: \(url.lastPathComponent) (ノード \(c.targets.count) 個)")
        } catch {
            message = loc("動きの保存エラー: \(error.localizedDescription)")
        }
    }
}
