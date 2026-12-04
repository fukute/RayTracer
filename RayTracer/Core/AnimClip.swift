import Foundation
import simd

// =====================================================================
// AnimClip.swift  — JSON シーンと glTF に共通の「アニメーション」の形
// ---------------------------------------------------------------------
// 【設計】
//   このアプリには 2 つのアニメーションの書き方があります:
//     ・JSON シーン … 物体ごとの keyframes (位置・回転[度]・拡大) とカメラの keyframes
//     ・glTF       … animations の sampler (時刻と値) と channel (どのノードのどの値か)
//   AnimClip は両方を表せる中立の形で、
//     JSON シーン ⇔ AnimClip ⇔ glTF
//   と変換します。動きを「シーン」と分けて別ファイル (.anim.json / glTF) に保存でき、
//   同じ動きを別のシーンに付け替えることもできます (対象は名前で探す)。
//
// 【学習ポイント】回転の補間
//   回転を「オイラー角 (X,Y,Z の度数)」のまま補間すると、軸の順番によって不自然に回ったり、
//   0°→360° のように 1 回転を表す値が glTF の「クォータニオン」では同じ値になってしまいます。
//   そこで変換時は、1 区間で 15° 以上回らないよう細かく区切ってからクォータニオンにし、
//   逆向きは前の値と ±360° の差が小さくなるよう角度を「つなぎ直し」ます (アンラップ)。
// =====================================================================

enum AnimTargetKind: String, Codable { case object, camera, light, node }

/// 動かす対象。別のシーンに付けるときは名前で探す (index は同じシーンでの手がかり)
struct AnimTarget: Codable, Hashable {
    var kind: AnimTargetKind
    var name: String
    var index: Int?
}

/// 何を動かすか: 位置 / 回転 (クォータニオン x,y,z,w) / 拡大 / カメラの注視点
enum AnimPath: String, Codable {
    case translation, rotation, scale, target
    /// カメラの「上」の向き (傾き・宙返り)
    case up
    /// JSON シーン由来の回転 (オイラー角 [度], R = Ry·Rx·Rz)。JSON に戻すとき元のキーをそのまま復元するため。
    /// glTF に書き出すときは使わない (同じ動きを rotation トラックが持っている)
    case eulerRotation
}

/// キーとキーの間のつなぎ方
enum AnimInterp: String, Codable {
    case linear = "LINEAR"      // 一定の速さ (回転は球面線形補間)
    case step = "STEP"          // 次のキーまで値を保つ
    case smooth = "SMOOTH"      // 始めと終わりがゆっくり (JSON シーンの既定)
    case curve = "CATMULLROM"   // キーを通るなめらかな曲線 (JSON シーンの "catmullrom")

    /// JSON シーンの interpolation の名前から
    static func fromJSON(_ s: String?) -> AnimInterp {
        switch s { case "linear": return .linear; case "catmullrom": return .curve; default: return .smooth }
    }
    var jsonName: String {
        switch self { case .linear, .step: return "linear"; case .curve: return "catmullrom"; case .smooth: return "smooth" }
    }
}

struct AnimTrack: Codable {
    var target: AnimTarget
    var path: AnimPath
    var interpolation: AnimInterp
    var times: [Double]
    var values: [[Double]]      // 位置・拡大・注視点 = 3 個, 回転 = 4 個 (x, y, z, w)

    /// 時刻 t の値
    func sample(_ t: Double) -> [Double] {
        guard let first = values.first else { return [] }
        if times.count < 2 || t <= times[0] { return first }
        if t >= times[times.count - 1] { return values[values.count - 1] }
        var k = 0
        while k + 1 < times.count && times[k + 1] < t { k += 1 }
        let t0 = times[k], t1 = times[k + 1]
        var a = (t - t0) / max(t1 - t0, 1e-12)
        switch interpolation {
        case .step: return values[k]
        case .smooth: a = a * a * (3 - 2 * a)
        case .linear: break
        case .curve:
            if path != .rotation {
                let p0 = values[max(k - 1, 0)], p1 = values[k], p2 = values[k + 1], p3 = values[min(k + 2, values.count - 1)]
                let u = a, u2 = a * a, u3 = a * a * a
                return (0..<min(p0.count, p1.count, p2.count, p3.count)).map { j in
                    0.5 * (2 * p1[j] + (p2[j] - p0[j]) * u + (2 * p0[j] - 5 * p1[j] + 4 * p2[j] - p3[j]) * u2
                           + (3 * p1[j] - p0[j] - 3 * p2[j] + p3[j]) * u3)
                }
            }
        }
        let v0 = values[k], v1 = values[k + 1]
        if path == .rotation && v0.count == 4 && v1.count == 4 {
            let q0 = simd_quatd(ix: v0[0], iy: v0[1], iz: v0[2], r: v0[3])
            var q1 = simd_quatd(ix: v1[0], iy: v1[1], iz: v1[2], r: v1[3])
            if simd_dot(q0.vector, q1.vector) < 0 { q1 = simd_quatd(vector: -q1.vector) }   // 近い方の回り方
            let q = simd_slerp(q0, q1, a).normalized
            return [q.imag.x, q.imag.y, q.imag.z, q.real]
        }
        return zip(v0, v1).map { $0 + ($1 - $0) * a }
    }

    /// SMOOTH を、fps ごとに区切った LINEAR に置き換える (glTF は SMOOTH を持たないため)
    func asLinear(fps: Double) -> AnimTrack {
        guard interpolation == .smooth || interpolation == .curve, times.count >= 2 else { return self }
        var out = self
        out.interpolation = .linear
        // 足し算を繰り返すと誤差で最後の 2 つがほぼ同じ時刻になる (glTF は「必ず増える」時刻が必要) ので、番号から計算
        let a = times[0], b = times[times.count - 1]
        let n = max(1, Int(((b - a) * max(fps, 1)).rounded(.up)))
        let ts = (0...n).map { a + (b - a) * Double($0) / Double(n) }
        out.times = ts
        out.values = ts.map { sample($0) }
        return out
    }
}

struct AnimClip: Codable {
    var format = "raytracer-animation"
    var version = 1
    var name = "Animation"
    var duration: Double = 0
    var fps: Double = 24
    var tracks: [AnimTrack] = []

    var isEmpty: Bool { tracks.isEmpty }
    var lastKeyTime: Double { tracks.compactMap { $0.times.last }.max() ?? 0 }
    var targets: [AnimTarget] {
        var seen = Set<AnimTarget>(), out: [AnimTarget] = []
        for t in tracks where !seen.contains(t.target) { seen.insert(t.target); out.append(t.target) }
        return out
    }
    func track(_ target: AnimTarget, _ path: AnimPath) -> AnimTrack? {
        tracks.first { $0.target == target && $0.path == path }
    }
    /// 複数のトラックの「全キーの時刻」+「fps ごとの時刻」(なめらか・回転トラックの形を保つため)
    static func resampleTimes(_ ts: [AnimTrack], fps: Double) -> [Double] {
        var set = Set<Double>()
        for t in ts { t.times.forEach { set.insert($0) } }
        let lo = set.min() ?? 0, hi = set.max() ?? 0
        if ts.contains(where: { $0.interpolation == .smooth || $0.interpolation == .curve }), hi > lo {
            let n = max(1, Int(((hi - lo) * max(fps, 1)).rounded(.up)))
            for k in 0...n { set.insert(((lo + (hi - lo) * Double(k) / Double(n)) * 1e6).rounded() / 1e6) }
        }
        return set.sorted()
    }
}

// MARK: - オイラー角 (このレンダラの順: R = Ry · Rx · Rz) ⇔ クォータニオン
enum EulerYXZ {
    static func quat(degrees e: Vec3) -> simd_quatd {
        let r = e * .pi / 180
        let qx = simd_quatd(angle: r.x, axis: SIMD3(1, 0, 0))
        let qy = simd_quatd(angle: r.y, axis: SIMD3(0, 1, 0))
        let qz = simd_quatd(angle: r.z, axis: SIMD3(0, 0, 1))
        return (qy * qx * qz).normalized
    }

    static func degrees(_ q: simd_quatd) -> Vec3 {
        let m = simd_double3x3(q.normalized)
        // R[row][col] = m.columns.col[row]
        let a = asin(max(-1, min(1, -m.columns.2.y)))                      // X
        var b: Double, c: Double
        if abs(cos(a)) > 1e-6 {
            b = atan2(m.columns.2.x, m.columns.2.z)                          // Y
            c = atan2(m.columns.0.y, m.columns.1.y)                          // Z
        } else {
            b = atan2(-m.columns.0.z, m.columns.0.x); c = 0
        }
        return Vec3(a, b, c) * 180 / .pi
    }

    /// 前の角度 prev に近くなるよう ±360° を足す (回転が逆戻りしないように)
    static func unwrap(_ e: Vec3, near prev: Vec3) -> Vec3 {
        var r = e
        for k in 0..<3 {
            while r[k] - prev[k] > 180 { r[k] -= 360 }
            while r[k] - prev[k] < -180 { r[k] += 360 }
        }
        return r
    }
}

// MARK: - JSON シーン ⇔ AnimClip
extension AnimClip {

    static func objectName(_ o: ObjectConfig, _ i: Int) -> String {
        if let n = o.name, !n.isEmpty { return n }
        return "\(o.type)\(i)"
    }

    /// JSON シーンのキーフレームを取り出す
    static func from(scene: SceneFile) -> AnimClip {
        var clip = AnimClip()
        clip.fps = scene.animation?.fps ?? 24
        for (i, o) in scene.objects.enumerated() {
            guard let anim = o.animation, !anim.keyframes.isEmpty else { continue }
            let target = AnimTarget(kind: .object, name: objectName(o, i), index: i)
            let interp = AnimInterp.fromJSON(anim.interpolation)
            let keys = anim.keyframes.sorted { $0.time < $1.time }
            func track(_ path: AnimPath, _ get: (ObjectKeyframe) -> [Double]?) -> AnimTrack? {
                let ks = keys.filter { get($0) != nil }
                guard !ks.isEmpty else { return nil }
                return AnimTrack(target: target, path: path, interpolation: interp,
                                 times: ks.map { $0.time }, values: ks.map { get($0)! })
            }
            if let t = track(.translation, { $0.position }) { clip.tracks.append(t) }
            if let t = track(.scale, { $0.scale }) { clip.tracks.append(t) }
            // 回転: オイラー角のキーを、15° 以内ごとに区切ってクォータニオンへ (オイラー補間との差を小さく)
            let rk = keys.filter { $0.rotation != nil }
            if !rk.isEmpty {
                let eul = AnimTrack(target: target, path: .translation, interpolation: interp,
                                    times: rk.map { $0.time }, values: rk.map { $0.rotation! })
                var ts: [Double] = [rk[0].time]
                for k in 0..<(rk.count - 1) {
                    let a = Vec3(rk[k].rotation![0], rk[k].rotation![1], rk[k].rotation![2])
                    let b = Vec3(rk[k + 1].rotation![0], rk[k + 1].rotation![1], rk[k + 1].rotation![2])
                    let diff = max(abs(b.x - a.x), max(abs(b.y - a.y), abs(b.z - a.z)))
                    let n = max(interp == .linear ? 1 : 8, Int((diff / 15).rounded(.up)))
                    for s in 1...n { ts.append(rk[k].time + (rk[k + 1].time - rk[k].time) * Double(s) / Double(n)) }
                }
                let qs: [[Double]] = ts.map { t in
                    let e = eul.sample(t)
                    let q = EulerYXZ.quat(degrees: Vec3(e[0], e[1], e[2]))
                    return [q.imag.x, q.imag.y, q.imag.z, q.real]
                }
                clip.tracks.append(AnimTrack(target: target, path: .rotation, interpolation: .linear, times: ts, values: qs))
                var orig = eul; orig.path = .eulerRotation
                clip.tracks.append(orig)
            }
        }
        if let ca = scene.camera.animation, !ca.keyframes.isEmpty {
            let target = AnimTarget(kind: .camera, name: "camera", index: nil)
            let interp = AnimInterp.fromJSON(ca.interpolation)
            let ks = ca.keyframes.sorted { $0.time < $1.time }
            clip.tracks.append(AnimTrack(target: target, path: .translation, interpolation: interp,
                                         times: ks.map { $0.time }, values: ks.map { $0.position }))
            clip.tracks.append(AnimTrack(target: target, path: .target, interpolation: interp,
                                         times: ks.map { $0.time }, values: ks.map { $0.target }))
            if ks.contains(where: { $0.up != nil }) {
                clip.tracks.append(AnimTrack(target: target, path: .up, interpolation: interp,
                                             times: ks.map { $0.time }, values: ks.map { $0.up ?? scene.camera.up }))
            }
        }
        for (i, l) in scene.lights.enumerated() {
            guard let la = l.animation else { continue }
            let ks = la.keyframes.filter { $0.position != nil }.sorted { $0.time < $1.time }
            guard !ks.isEmpty else { continue }
            clip.tracks.append(AnimTrack(target: AnimTarget(kind: .light, name: "light\(i)", index: i), path: .translation,
                                         interpolation: .smooth, times: ks.map { $0.time }, values: ks.map { $0.position! }))
        }
        clip.duration = scene.animation?.duration ?? clip.lastKeyTime
        return clip
    }

    /// クリップの動きを JSON シーンに付ける (対象は名前で探し、見つからなければ同じ番号の物)。
    /// 戻り値: 付けられた対象の数と、見つからなかった対象の名前
    @discardableResult
    func apply(to scene: inout SceneFile) -> (applied: Int, missing: [String]) {
        var applied = 0
        var missing: [String] = []
        for target in targets {
            switch target.kind {
            case .object, .node:
                let names = scene.objects.enumerated().map { AnimClip.objectName($0.element, $0.offset) }
                var oi = names.firstIndex(of: target.name)
                if oi == nil, target.kind == .object, let idx = target.index, scene.objects.indices.contains(idx) { oi = idx }
                guard let i = oi else { missing.append(target.name); continue }
                let tr = track(target, .translation), sc = track(target, .scale)
                let er = track(target, .eulerRotation)
                let ro = er == nil ? track(target, .rotation) : nil
                let present = [tr, er, ro, sc].compactMap { $0 }
                guard let firstTrack = present.first else { continue }
                // すべてのトラックが同じ時刻・同じ補間なら、キーをそのまま使う。違うときは fps ごとに取り直して linear に
                let same = present.allSatisfy { $0.times == firstTrack.times && $0.interpolation == firstTrack.interpolation }
                let times = same ? firstTrack.times : AnimClip.resampleTimes(present, fps: fps)
                var prevE: Vec3? = nil
                let keys: [ObjectKeyframe] = times.map { t in
                    var k = ObjectKeyframe(time: t)
                    if let v = tr?.sample(t), v.count >= 3 { k.position = Array(v.prefix(3)) }
                    if let v = sc?.sample(t), v.count >= 3 { k.scale = Array(v.prefix(3)) }
                    if let v = er?.sample(t), v.count >= 3 { k.rotation = Array(v.prefix(3)) }
                    if let v = ro?.sample(t), v.count == 4 {
                        var e = EulerYXZ.degrees(simd_quatd(ix: v[0], iy: v[1], iz: v[2], r: v[3]))
                        if let p = prevE { e = EulerYXZ.unwrap(e, near: p) }
                        prevE = e
                        k.rotation = [e.x, e.y, e.z]
                    }
                    return k
                }
                let interpName = same ? firstTrack.interpolation.jsonName : "linear"
                scene.objects[i].animation = ObjectAnimConfig(keyframes: keys, interpolation: interpName)
                applied += 1
            case .camera:
                guard let tr = track(target, .translation) else { continue }
                let tg = track(target, .target), ro = track(target, .rotation), upT = track(target, .up)
                let present = [tr, tg, ro, upT].compactMap { $0 }
                let same = present.allSatisfy { $0.times == tr.times && $0.interpolation == tr.interpolation }
                let camTimes = same ? tr.times : AnimClip.resampleTimes(present, fps: fps)
                let dist = max(0.1, (scene.camera.posVec - scene.camera.targetVec).length)
                let keys: [CameraKeyframe] = camTimes.map { t in
                    let p = tr.sample(t)
                    var target3 = scene.camera.target
                    var up3: [Double]? = upT?.sample(t).prefix(3).map { $0 }
                    if let g = tg?.sample(t), g.count >= 3 {
                        target3 = Array(g.prefix(3))
                    } else if let q = ro?.sample(t), q.count == 4 {
                        // glTF のカメラは回転で向きを持つ → 前 (-Z) の方向に dist 進んだ点を注視点にする
                        let f = simd_quatd(ix: q[0], iy: q[1], iz: q[2], r: q[3]).act(SIMD3<Double>(0, 0, -1))
                        target3 = [p[0] + f.x * dist, p[1] + f.y * dist, p[2] + f.z * dist]
                        if up3 == nil {
                            let u = simd_quatd(ix: q[0], iy: q[1], iz: q[2], r: q[3]).act(SIMD3<Double>(0, 1, 0))
                            if u.y < 0.999 { up3 = [u.x, u.y, u.z] }        // 傾いているときだけ記録
                        }
                    }
                    return CameraKeyframe(time: t, position: Array(p.prefix(3)), target: target3, up: up3)
                }
                scene.camera.animation = CameraAnimConfig(keyframes: keys,
                                                          interpolation: same ? tr.interpolation.jsonName : "linear")
                applied += 1
            case .light:
                guard let idx = target.index, scene.lights.indices.contains(idx), let tr = track(target, .translation) else {
                    missing.append(target.name); continue
                }
                scene.lights[idx].animation = LightAnimConfig(keyframes: zip(tr.times, tr.values).map {
                    LightKeyframe(time: $0.0, position: Array($0.1.prefix(3)))
                })
                applied += 1
            }
        }
        let dur = max(duration, lastKeyTime)
        if dur > 0 {
            scene.animation = AnimationConfig(duration: dur, fps: fps, startTime: 0, endTime: dur,
                                              outputFormat: scene.animation?.outputFormat ?? "mp4", outputPath: nil)
        }
        return (applied, missing)
    }
}

// MARK: - glTF ⇔ AnimClip
extension AnimClip {

    /// glTF の animations[index] を取り出す (対象はノード)。index = nil ならすべてをまとめる
    static func from(gltf doc: GLTFDocument, index: Int? = 0) -> AnimClip {
        var clip = AnimClip()
        let anims = doc.array("animations")
        let list = index.map { anims.indices.contains($0) ? [anims[$0]] : [] } ?? anims
        for a in list {
            if clip.name == "Animation", let n = a["name"] as? String, !n.isEmpty { clip.name = n }
            let samplers = GLTFDocument.dicts(a["samplers"])
            for ch in GLTFDocument.dicts(a["channels"]) {
                guard let si = GLTFDocument.int(ch["sampler"]), samplers.indices.contains(si),
                      let tg = GLTFDocument.dict(ch["target"]), let node = GLTFDocument.int(tg["node"]),
                      let pathS = tg["path"] as? String, let path = AnimPath(rawValue: pathS), path != .target else { continue }
                let s = samplers[si]
                guard let inp = GLTFDocument.int(s["input"]), let out = GLTFDocument.int(s["output"]),
                      let tIn = doc.readFloats(inp), let vOut = doc.readFloats(out) else { continue }
                let comps = path == .rotation ? 4 : 3
                guard vOut.comps == comps else { continue }
                let interpS = s["interpolation"] as? String ?? "LINEAR"
                let cubic = interpS == "CUBICSPLINE"
                var values: [[Double]] = []
                for k in 0..<tIn.count {
                    // CUBICSPLINE は (入りの接線, 値, 出の接線) の 3 組 → 値だけ使う
                    let e = cubic ? (3 * k + 1) : k
                    guard (e + 1) * comps <= vOut.values.count else { break }
                    values.append((0..<comps).map { Double(vOut.values[e * comps + $0]) })
                }
                let times = tIn.values.prefix(values.count).map { Double($0) }
                clip.tracks.append(AnimTrack(target: AnimTarget(kind: .node, name: doc.nodeName(node), index: node),
                                             path: path, interpolation: interpS == "STEP" ? .step : .linear,
                                             times: Array(times), values: values))
            }
        }
        clip.duration = clip.lastKeyTime
        return clip
    }

    /// クリップを glTF に書き込む (animations[replace] を置き換え。無ければ追加)。
    /// 対象のノードは「同じ番号で同じ名前」→「名前」の順で探す。カメラは camera を持つノードに付ける。
    @discardableResult
    func write(to doc: GLTFDocument, replace: Int? = 0) -> (applied: Int, missing: [String]) {
        var samplers: [[String: Any]] = []
        var channels: [[String: Any]] = []
        var missing: [String] = []
        var applied = Set<Int>()
        let nodes = doc.nodes
        func findNode(_ t: AnimTarget) -> Int? {
            if t.kind == .camera { return nodes.indices.first { GLTFDocument.int(nodes[$0]["camera"]) != nil } }
            if let i = t.index, t.kind == .node, nodes.indices.contains(i), doc.nodeName(i) == t.name { return i }
            return nodes.indices.first { doc.nodeName($0) == t.name }
        }
        func floats(_ a: [Double]) -> Data {
            var d = Data(capacity: a.count * 4)
            for v in a { var f = Float(v).bitPattern.littleEndian; withUnsafeBytes(of: &f) { d.append(contentsOf: $0) } }
            return d
        }
        func addSampler(_ times: [Double], _ values: [[Double]], comps: Int, interp: AnimInterp) -> Int {
            let flat = values.flatMap { Array($0.prefix(comps)) + [Double](repeating: 0, count: max(0, comps - $0.count)) }
            let acc = doc.addStreams([
                GLTFDocument.Stream(bytes: floats(times), count: times.count, type: "SCALAR", comps: 1, componentType: 5126,
                                    target: 0, minMax: ([Float(times.first ?? 0)], [Float(times.last ?? 0)])),
                GLTFDocument.Stream(bytes: floats(flat), count: values.count, type: comps == 4 ? "VEC4" : "VEC3", comps: comps,
                                    componentType: 5126, target: 0, minMax: nil),
            ])
            samplers.append(["input": acc[0], "output": acc[1], "interpolation": interp == .step ? "STEP" : "LINEAR"])
            return samplers.count - 1
        }
        var used = Set<String>()                          // 同じノード・同じ値に 2 本の線は付けられない (仕様)
        func claim(_ ni: Int, _ path: String) -> Bool { used.insert("\(ni)/\(path)").inserted }
        for target in targets {
            guard let ni = findNode(target) else { missing.append(target.name); continue }
            // カメラの「注視点」トラックは、ノードの回転 (前 = -Z が注視点を向く) に置き換える
            if target.kind == .camera, let tr = track(target, .translation), let tg = track(target, .target),
               claim(ni, "translation"), claim(ni, "rotation") {
                let lt = tr.asLinear(fps: fps), lg = tg.asLinear(fps: fps)
                let lu = track(target, .up)?.asLinear(fps: fps)
                var ts = Set(lt.times); lg.times.forEach { ts.insert($0) }
                lu?.times.forEach { ts.insert($0) }
                let times = ts.sorted()
                var prevQ: simd_quatd? = nil
                let rot: [[Double]] = times.map { t in
                    let p = lt.sample(t), g = lg.sample(t)
                    var up = SIMD3<Double>(0, 1, 0)
                    if let u = lu?.sample(t), u.count >= 3, simd_length(SIMD3(u[0], u[1], u[2])) > 1e-9 { up = SIMD3(u[0], u[1], u[2]) }
                    var q = GLTFDocument.lookRotation(forward: SIMD3(g[0] - p[0], g[1] - p[1], g[2] - p[2]), up: up)
                    if let pq = prevQ, simd_dot(pq.vector, q.vector) < 0 { q = simd_quatd(vector: -q.vector) }
                    prevQ = q
                    return [q.imag.x, q.imag.y, q.imag.z, q.real]
                }
                channels.append(["sampler": addSampler(lt.times, lt.values, comps: 3, interp: .linear),
                                 "target": ["node": ni, "path": "translation"] as [String: Any]])
                channels.append(["sampler": addSampler(times, rot, comps: 4, interp: .linear),
                                 "target": ["node": ni, "path": "rotation"] as [String: Any]])
                applied.insert(ni)
                continue
            }
            for path in [AnimPath.translation, .rotation, .scale] {
                guard let t0 = track(target, path) else { continue }
                let t = t0.asLinear(fps: fps)
                guard !t.times.isEmpty, claim(ni, path.rawValue) else { continue }
                channels.append(["sampler": addSampler(t.times, t.values, comps: path == .rotation ? 4 : 3, interp: t.interpolation),
                                 "target": ["node": ni, "path": path.rawValue] as [String: Any]])
                applied.insert(ni)
            }
        }
        var anims = doc.array("animations")
        if channels.isEmpty {
            if let r = replace, anims.indices.contains(r) { anims.remove(at: r) }
        } else {
            let a: [String: Any] = ["name": name, "samplers": samplers, "channels": channels]
            if let r = replace, anims.indices.contains(r) { anims[r] = a } else { anims.append(a) }
        }
        if anims.isEmpty { doc.json.removeValue(forKey: "animations") } else { doc.setArray("animations", anims) }
        return (applied.count, missing)
    }
}

// MARK: - アニメーションだけのファイル (.anim.json / glTF)
enum AnimationFile {
    enum FileError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    /// 拡張子で形式を決めて保存: .json → JSON / .glb, .gltf → 動きだけを持つ glTF
    static func save(_ clip: AnimClip, to url: URL) throws {
        switch url.pathExtension.lowercased() {
        case "glb", "gltf":
            // 対象ごとに空のノード (名前つき) を作り、そこに動きを付けた glTF
            let doc = GLTFDocument()
            for t in clip.targets {
                var trs = GLTFDocument.TRS()
                if let v = clip.track(t, .translation)?.values.first, v.count >= 3 { trs.t = SIMD3(v[0], v[1], v[2]) }
                if let v = clip.track(t, .rotation)?.values.first, v.count == 4 { trs.r = simd_quatd(ix: v[0], iy: v[1], iz: v[2], r: v[3]) }
                if let v = clip.track(t, .scale)?.values.first, v.count >= 3 { trs.s = SIMD3(v[0], v[1], v[2]) }
                let ni: Int
                if t.kind == .camera {
                    ni = doc.addCamera(eye: trs.t, target: trs.t + SIMD3(0, 0, -1), yfovDegrees: 40)
                    doc.renameNode(ni, t.name)
                } else {
                    ni = doc.addNode(name: t.name, mesh: nil, translation: trs.t, parent: nil)
                    doc.setTRS(ni, trs)
                }
                if t.kind == .light {                         // 光源は extras に印を残す (読み戻し用)
                    let extras: [String: Any] = ["raytracerTarget": "light", "index": t.index ?? 0]
                    doc.updateNode(ni) { $0["extras"] = extras }
                }
            }
            clip.write(to: doc, replace: nil)
            try doc.save(to: url)
        default:
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(clip).write(to: url)
        }
    }

    /// .json (AnimClip) か glTF (animations) から読み込む
    static func load(_ url: URL) throws -> AnimClip {
        switch url.pathExtension.lowercased() {
        case "glb", "gltf":
            let doc = try GLTFDocument(url: url)
            var clip = AnimClip.from(gltf: doc, index: nil)
            guard !clip.isEmpty else { throw FileError.message(loc("glTF にアニメーションがありません")) }
            // このアプリが書いた glTF なら、カメラ・光源の印を戻す
            for k in clip.tracks.indices {
                guard let ni = clip.tracks[k].target.index else { continue }
                let n = doc.node(ni)
                if GLTFDocument.int(n["camera"]) != nil && clip.tracks[k].target.name == "camera" {
                    clip.tracks[k].target = AnimTarget(kind: .camera, name: "camera", index: nil)
                } else if let ex = GLTFDocument.dict(n["extras"]), ex["raytracerTarget"] as? String == "light" {
                    clip.tracks[k].target = AnimTarget(kind: .light, name: doc.nodeName(ni), index: GLTFDocument.int(ex["index"]))
                }
            }
            clip.fps = 24
            return clip
        default:
            let data = try Data(contentsOf: url)
            let clip = try JSONDecoder().decode(AnimClip.self, from: data)
            guard clip.format == "raytracer-animation" else { throw FileError.message(loc("アニメーションのファイルではありません")) }
            return clip
        }
    }
}
