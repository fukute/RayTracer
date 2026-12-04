import Foundation
import SwiftUI
import simd

// =====================================================================
// AnimationEditing.swift
// ---------------------------------------------------------------------
// キーフレームの「追加・削除・移動」と、自動キー・再生の処理です。
//
// 【学習ポイント】キーフレームアニメーションの編集
//   ・キーフレームを打つ = 「この時刻の姿勢はこれ」と記録すること
//   ・自動キー (Auto Keying): すでにアニメーションを持つ物を動かすと、
//     現在時刻に自動でキーが打たれる (Blender の自動キー挿入と同じ)
//   ・キーが無い物を動かした場合は、アニメーションではなく「基本の位置」
//     を書き換える。→ 先に [◆ キー挿入] で最初のキーを打つとアニメ化される
//
// 対応状況 (レンダラの実装に合わせています):
//   オブジェクト … 位置・回転・拡大率
//   カメラ       … 位置・注視点
//   光源         … 位置 (点光源・スポット・面光源)
// =====================================================================

/// タイムライン1行分 (1つの要素のキー一覧)
struct TimelineTrack: Identifiable {
    var id: String { "\(selection)" }
    var selection: Selection
    var name: String
    var times: [Double]
}

extension EditorState {

    /// 2つの時刻を「同じキー」とみなす許容差 (秒)
    static let keyEpsilon = 0.001
    private func same(_ a: Double, _ b: Double) -> Bool { abs(a - b) < Self.keyEpsilon }

    // =================================================================
    // MARK: - 自動キー対応の書き込み (position/rotation/scale のセッターから呼ばれる)
    // =================================================================

    /// オブジェクトの姿勢を書き換える。キーがあれば現在時刻のキーを更新、無ければ基本値を更新。
    func writeObject(_ i: Int, _ change: (inout Transform) -> Void) {
        var t = AnimEval.transform(of: scene.objects[i], at: currentTime)
        change(&t)
        if scene.objects[i].animation?.keyframes.isEmpty == false {
            upsertObjectKey(i, time: currentTime, t)      // 自動キー
        } else {
            var cfg = scene.objects[i].transform ?? TransformConfig()
            cfg.position = arr(t.position)
            cfg.rotation = arr(t.rotation)
            cfg.scale = arr(t.scale)
            scene.objects[i].transform = cfg
        }
    }

    func writeLight(_ i: Int, position: Vec3) {
        if scene.lights[i].animation?.keyframes.isEmpty == false {
            upsertLightKey(i, time: currentTime, position)
        } else {
            scene.lights[i].position = arr(position)
        }
    }

    /// カメラの位置/注視点を書き換える (nil の項目は現在の値のまま)
    func writeCamera(position: Vec3? = nil, target: Vec3? = nil) {
        let pose = AnimEval.cameraPose(of: scene.camera, at: currentTime)
        let p = position ?? pose.pos, tg = target ?? pose.target
        if scene.camera.animation?.keyframes.isEmpty == false {
            upsertCameraKey(time: currentTime, p, tg)
        } else {
            scene.camera.position = arr(p)
            scene.camera.target = arr(tg)
        }
    }

    /// カメラの「上」を書き換える (傾きを持つ動きならキー、無ければ基本値)
    func writeCameraUp(_ up: Vec3) {
        if var anim = scene.camera.animation, anim.keyframes.contains(where: { $0.up != nil }) {
            let pose = AnimEval.cameraPose(of: scene.camera, at: currentTime)
            upsertCameraKey(time: currentTime, pose.pos, pose.target)
            anim = scene.camera.animation ?? anim
            if let k = anim.keyframes.firstIndex(where: { same($0.time, currentTime) }) { anim.keyframes[k].up = arr(up) }
            scene.camera.animation = anim
        } else {
            scene.camera.up = arr(up)
        }
    }

    /// カメラの角度 (注視点のまわり): x = 方位角[度] (+Z から見て右回り), y = 仰角[度], z = 距離。
    /// 数値で入れると、注視点を中心にカメラの位置を回す
    var cameraOrbitBinding: Binding<Vec3> {
        Binding(get: { [unowned self] in
                    let pose = AnimEval.cameraPose(of: self.scene.camera, at: self.currentTime)
                    let d = pose.pos - pose.target
                    let dist = max(d.length, 1e-6)
                    return Vec3(atan2(d.x, d.z) * 180 / .pi, asin(max(-1, min(1, d.y / dist))) * 180 / .pi, dist)
                },
                set: { [unowned self] v in
                    self.recordUndo(coalescing: "camOrbit")
                    let pose = AnimEval.cameraPose(of: self.scene.camera, at: self.currentTime)
                    let a = v.x * .pi / 180, e = max(-89.9, min(89.9, v.y)) * .pi / 180, dist = max(0.01, v.z)
                    let p = pose.target + Vec3(cos(e) * sin(a), sin(e), cos(e) * cos(a)) * dist
                    self.writeCamera(position: p)
                })
    }

    /// カメラの傾き (ロール, 度)。0 = 水平
    var cameraRollBinding: Binding<Double> {
        func frame() -> (f: Vec3, r0: Vec3, u0: Vec3) {
            let pose = AnimEval.cameraPose(of: scene.camera, at: currentTime)
            let f = (pose.target - pose.pos).normalized
            var r0 = f.cross(Vec3(0, 1, 0))
            if r0.lengthSquared < 1e-10 { r0 = f.cross(Vec3(0, 0, -1)) }
            r0 = r0.normalized
            return (f, r0, r0.cross(f))
        }
        return Binding(get: { [unowned self] in
                           let fr = frame()
                           let up = AnimEval.cameraUp(of: self.scene.camera, at: self.currentTime)
                           return atan2(up.dot(fr.r0), up.dot(fr.u0)) * 180 / .pi
                       },
                       set: { [unowned self] deg in
                           self.recordUndo(coalescing: "camRoll")
                           let fr = frame(), t = deg * .pi / 180
                           self.writeCameraUp(fr.u0 * cos(t) + fr.r0 * sin(t))
                       })
    }

    /// 光の向きを角度で: x = 方位角[度], y = 仰角[度] (下向きはマイナス)。directional / spot 用
    func lightAngleBinding(_ i: Int) -> Binding<Vec3> {
        Binding(get: { [unowned self] in
                    guard self.scene.lights.indices.contains(i) else { return .zero }
                    let d = vec(self.scene.lights[i].direction, default: Vec3(0, -1, 0)).normalized
                    return Vec3(atan2(d.x, d.z) * 180 / .pi, asin(max(-1, min(1, d.y))) * 180 / .pi, 0)
                },
                set: { [unowned self] v in
                    guard self.scene.lights.indices.contains(i) else { return }
                    self.recordUndo(coalescing: "lightAngle\(i)")
                    let a = v.x * .pi / 180, e = v.y * .pi / 180
                    self.scene.lights[i].direction = [cos(e) * sin(a), sin(e), cos(e) * cos(a)]
                })
    }

    /// カメラの注視点 (アニメーション対応)。インスペクタの数値入力用。
    var cameraTargetBinding: Binding<Vec3> {
        Binding(get: { [unowned self] in AnimEval.cameraPose(of: self.scene.camera, at: self.currentTime).target },
                set: { [unowned self] in
                    self.recordUndo(coalescing: "camTarget")
                    self.writeCamera(target: $0)
                })
    }

    // =================================================================
    // MARK: - キーの追加 (upsert = あれば更新、無ければ挿入)
    // =================================================================

    private func upsertObjectKey(_ i: Int, time: Double, _ t: Transform) {
        var anim = scene.objects[i].animation ?? ObjectAnimConfig(keyframes: [], interpolation: "smooth")
        if let k = anim.keyframes.firstIndex(where: { same($0.time, time) }) {
            anim.keyframes[k].position = arr(t.position)
            anim.keyframes[k].rotation = arr(t.rotation)
            anim.keyframes[k].scale = arr(t.scale)
        } else {
            anim.keyframes.append(ObjectKeyframe(time: time, position: arr(t.position),
                                                 rotation: arr(t.rotation), scale: arr(t.scale)))
            anim.keyframes.sort { $0.time < $1.time }      // 補間は時刻順を前提にしている
        }
        scene.objects[i].animation = anim
    }

    private func upsertLightKey(_ i: Int, time: Double, _ p: Vec3) {
        var anim = scene.lights[i].animation ?? LightAnimConfig(keyframes: [])
        if let k = anim.keyframes.firstIndex(where: { same($0.time, time) }) {
            anim.keyframes[k].position = arr(p)
        } else {
            anim.keyframes.append(LightKeyframe(time: time, position: arr(p)))
            anim.keyframes.sort { $0.time < $1.time }
        }
        scene.lights[i].animation = anim
    }

    private func upsertCameraKey(time: Double, _ p: Vec3, _ target: Vec3) {
        var anim = scene.camera.animation ?? CameraAnimConfig(keyframes: [], interpolation: "smooth")
        // 傾き (up) を持つ動き (宙返りなど) なら、新しいキーにも今の傾きを入れる
        let upNow: [Double]? = anim.keyframes.contains { $0.up != nil } ? arr(AnimEval.cameraUp(of: scene.camera, at: time)) : nil
        if let k = anim.keyframes.firstIndex(where: { same($0.time, time) }) {
            anim.keyframes[k].position = arr(p)
            anim.keyframes[k].target = arr(target)
        } else {
            anim.keyframes.append(CameraKeyframe(time: time, position: arr(p), target: arr(target), up: upNow))
            anim.keyframes.sort { $0.time < $1.time }
        }
        scene.camera.animation = anim
    }

    // =================================================================
    // MARK: - 選択・時刻を指定したキー操作 (タイムラインと右クリックメニュー共通)
    // =================================================================

    /// sel の要素に、時刻 time の「いまの姿勢」でキーを打つ。Undo は呼び出し側で保存する。
    func addKey(_ sel: Selection, at time: Double) {
        switch sel {
        case .object(let i) where scene.objects.indices.contains(i):
            upsertObjectKey(i, time: time, AnimEval.transform(of: scene.objects[i], at: time))
        case .light(let i) where scene.lights.indices.contains(i):
            if let p = AnimEval.lightPosition(of: scene.lights[i], at: time) { upsertLightKey(i, time: time, p) }
        case .camera:
            let pose = AnimEval.cameraPose(of: scene.camera, at: time)
            upsertCameraKey(time: time, pose.pos, pose.target)
        default: break
        }
    }

    /// 選択物に現在時刻でキーを打つ (ボタン/メニュー用)
    func insertKeyframe() {
        guard selection != .none else { return }
        recordUndo()
        addKey(selection, at: currentTime)
    }

    /// 選択物の現在時刻のキーを削除
    func deleteKeyframe() {
        guard hasKeyframe() else { return }
        recordUndo()
        removeKey(selection, at: currentTime)
    }

    /// 現在時刻 (または指定時刻) に選択物のキーがあるか
    func hasKeyframe(at time: Double? = nil) -> Bool {
        let t = time ?? currentTime
        return keyTimes(selection).contains { same($0, t) }
    }

    /// sel の要素が持つキーの時刻一覧
    func keyTimes(_ sel: Selection) -> [Double] {
        switch sel {
        case .object(let i) where scene.objects.indices.contains(i): return AnimEval.keyTimes(of: scene.objects[i])
        case .light(let i) where scene.lights.indices.contains(i):   return AnimEval.keyTimes(of: scene.lights[i])
        case .camera:                                                 return AnimEval.keyTimes(of: scene.camera)
        default: return []
        }
    }

    /// キーを削除。最後の1個を消すときは、その姿勢を基本値に書き戻して、
    /// 「消した瞬間に物が元の場所へ飛ぶ」ことを防ぐ。
    func removeKey(_ sel: Selection, at time: Double) {
        switch sel {
        case .object(let i) where scene.objects.indices.contains(i):
            guard var anim = scene.objects[i].animation else { return }
            if anim.keyframes.count == 1 {
                let t = AnimEval.transform(of: scene.objects[i], at: time)
                var cfg = scene.objects[i].transform ?? TransformConfig()
                cfg.position = arr(t.position); cfg.rotation = arr(t.rotation); cfg.scale = arr(t.scale)
                scene.objects[i].transform = cfg
            }
            anim.keyframes.removeAll { same($0.time, time) }
            scene.objects[i].animation = anim.keyframes.isEmpty ? nil : anim

        case .light(let i) where scene.lights.indices.contains(i):
            guard var anim = scene.lights[i].animation else { return }
            if anim.keyframes.count == 1, let p = AnimEval.lightPosition(of: scene.lights[i], at: time) {
                scene.lights[i].position = arr(p)
            }
            anim.keyframes.removeAll { same($0.time, time) }
            scene.lights[i].animation = anim.keyframes.isEmpty ? nil : anim

        case .camera:
            guard var anim = scene.camera.animation else { return }
            if anim.keyframes.count == 1 {
                let pose = AnimEval.cameraPose(of: scene.camera, at: time)
                scene.camera.position = arr(pose.pos); scene.camera.target = arr(pose.target)
            }
            anim.keyframes.removeAll { same($0.time, time) }
            scene.camera.animation = anim.keyframes.isEmpty ? nil : anim

        default: break
        }
    }

    /// キーの時刻を from → to に動かす (タイムラインでのドラッグ用)。
    /// 移動先に別のキーがあれば、それを置き換える。
    func moveKey(_ sel: Selection, from: Double, to: Double) {
        let dest = max(0, to)
        func move<K>(_ keys: inout [K], time: WritableKeyPath<K, Double>) {
            guard let idx = keys.firstIndex(where: { same($0[keyPath: time], from) }) else { return }
            keys.removeAll { same($0[keyPath: time], dest) && !same($0[keyPath: time], from) }
            if let k = keys.firstIndex(where: { same($0[keyPath: time], from) }) { keys[k][keyPath: time] = dest }
            else { keys[idx][keyPath: time] = dest }
            keys.sort { $0[keyPath: time] < $1[keyPath: time] }
        }
        switch sel {
        case .object(let i) where scene.objects.indices.contains(i):
            scene.objects[i].animation?.keyframes.sort { $0.time < $1.time }
            if var a = scene.objects[i].animation { move(&a.keyframes, time: \.time); scene.objects[i].animation = a }
        case .light(let i) where scene.lights.indices.contains(i):
            if var a = scene.lights[i].animation { move(&a.keyframes, time: \.time); scene.lights[i].animation = a }
        case .camera:
            if var a = scene.camera.animation { move(&a.keyframes, time: \.time); scene.camera.animation = a }
        default: break
        }
    }

    // =================================================================
    // MARK: - 補間方法 (キーとキーの間のつなぎ方)
    // =================================================================
    // "linear" = 一定の速さ / それ以外("smooth") = 始めと終わりがゆっくり (イーズ)
    // 光源は常に smooth です。

    func isLinear(_ sel: Selection) -> Bool {
        switch sel {
        case .object(let i) where scene.objects.indices.contains(i):
            return scene.objects[i].animation?.interpolation == "linear"
        case .camera:
            return scene.camera.animation?.interpolation == "linear"
        default: return false
        }
    }

    /// 補間の名前: "smooth" / "linear" / "catmullrom"
    func interpolationName(_ sel: Selection) -> String {
        switch sel {
        case .object(let i) where scene.objects.indices.contains(i):
            return scene.objects[i].animation?.interpolation ?? "smooth"
        case .camera:
            return scene.camera.animation?.interpolation ?? "smooth"
        default: return "smooth"
        }
    }

    func setInterpolation(_ sel: Selection, _ name: String) {
        recordUndo()
        switch sel {
        case .object(let i) where scene.objects.indices.contains(i):
            scene.objects[i].animation?.interpolation = name
        case .camera:
            scene.camera.animation?.interpolation = name
        default: break
        }
    }

    func setLinear(_ sel: Selection, _ linear: Bool) {
        recordUndo()
        let name = linear ? "linear" : "smooth"
        switch sel {
        case .object(let i) where scene.objects.indices.contains(i):
            scene.objects[i].animation?.interpolation = name
        case .camera:
            scene.camera.animation?.interpolation = name
        default: break
        }
    }

    // =================================================================
    // MARK: - タイムライン用データ
    // =================================================================

    /// アニメーション全体の長さ (秒)
    var duration: Double { max(0.1, scene.animation?.duration ?? 5) }
    var fps: Double { max(1, scene.animation?.fps ?? 24) }

    /// タイムラインに出す行: 「キーを持つ要素」+「いま選択中の要素」
    /// (選択中のものは、まだキーが無くても行を出す → そこからキーを打ち始められる)
    func timelineTracks() -> [TimelineTrack] {
        var out: [TimelineTrack] = []
        func wanted(_ sel: Selection, hasKeys: Bool) -> Bool { hasKeys || selection == sel }
        for (i, o) in scene.objects.enumerated() {
            let times = AnimEval.keyTimes(of: o)
            if wanted(.object(i), hasKeys: !times.isEmpty) {
                out.append(TimelineTrack(selection: .object(i), name: o.name ?? o.type, times: times))
            }
        }
        for (i, l) in scene.lights.enumerated() where l.position != nil {
            let times = AnimEval.keyTimes(of: l)
            if wanted(.light(i), hasKeys: !times.isEmpty) {
                let n = EditorCatalog.lights.first { $0.0 == l.type }?.1 ?? l.type
                out.append(TimelineTrack(selection: .light(i), name: loc("光源: \(n)"), times: times))
            }
        }
        let ct = AnimEval.keyTimes(of: scene.camera)
        if wanted(.camera, hasKeys: !ct.isEmpty) {
            out.append(TimelineTrack(selection: .camera, name: loc("カメラ"), times: ct))
        }
        return out
    }

    // =================================================================
    // MARK: - 再生
    // =================================================================

    /// 再生/停止の切り替え。タイマーで currentTime を進める (終端でループ)。
    func togglePlay() {
        if isPlaying { stopPlay(); return }
        isPlaying = true
        let interval = 1.0 / fps
        playTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                var t = self.currentTime + interval
                if t > self.duration { t = 0 }               // ループ再生
                self.currentTime = t
            }
        }
    }

    func stopPlay() {
        playTimer?.invalidate()
        playTimer = nil
        isPlaying = false
    }
}
