import Foundation
import simd

// =====================================================================
// CameraWork.swift — カメラワーク (動き) の自動生成
// ---------------------------------------------------------------------
// 「カメラが周りを一周」「物体がその場で回転」に加えて、それらを組み合わせた
// ダイナミックなカメラアングルを自動で作ります。
//   ・ダイナミック … 一周しながら上がって下がり、途中で 2 回寄って離れる。物体も回転
//   ・らせん上昇   … 低い位置から見上げ → 上から見下ろすまで 1.5 周
//   ・フライバイ   … 遠くから近づき、すぐ横を通り過ぎて離れていく
//   ・おまかせ     … 毎回ちがう通り道 (乱数) をなめらかにつないだ動き
//
// 【学習ポイント】円柱座標でカメラを動かす
//   注視点 (中心) からの「角度 a」「水平の距離 r」「高さ y」の 3 つを時間の関数にすると、
//   位置 = 中心 + (r·sin a, y, r·cos a) で、いつも中心を見ながら回り込む動きが作れます。
//   通り道の点 (ウェイポイント) をなめらかにつなぐには Catmull-Rom 曲線を使います。
// =====================================================================

enum CameraWork: String, CaseIterable, Identifiable {
    case orbit = "カメラが周りを一周"
    case spin = "物体がその場で回転"
    case orbitSpin = "一周 + 物体の回転"
    case dynamic = "ダイナミック (一周・上下・寄り引き + 回転)"
    case spiral = "らせん上昇 (見上げ → 見下ろし)"
    case flyby = "フライバイ (近づいて通り過ぎる)"
    case random = "おまかせ (毎回ちがうアングル)"
    case sphere = "全方向 360° (上・下を通って一回り)"
    case tumble = "宙返り + 一周 (縦 2 回転)"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .orbit: return "camera.rotate"
        case .spin: return "arrow.triangle.2.circlepath"
        case .orbitSpin: return "rotate.3d"
        case .dynamic: return "sparkles"
        case .spiral: return "tornado"
        case .flyby: return "airplane"
        case .random: return "dice"
        case .sphere: return "globe"
        case .tumble: return "arrow.clockwise.circle"
        }
    }

    /// 床の下も通るので、床が無いシーン用
    var needsNoFloor: Bool { self == .sphere || self == .tumble }

    /// このシーンで使えるか (床があるときは全方向の動きは使わない)
    static func available(hasFloor: Bool) -> [CameraWork] {
        allCases.filter { !hasFloor || !$0.needsNoFloor }
    }

    /// カメラを動かすか / 物体を回すか (既定)
    var movesCamera: Bool { self != .spin }
    var spinsObjects: Bool { self == .spin || self == .orbitSpin || self == .dynamic || self == .tumble }

    // MARK: - シーン (JSON) に付ける
    /// - Parameters:
    ///   - spin: 物体も回転させるか (nil = 種類ごとの既定)
    /// - Returns: ログに出す説明
    @discardableResult
    static func apply(_ work: CameraWork, to scene: inout SceneFile, duration: Double, fps: Double = 24,
                      spin: Bool? = nil, seed: UInt64? = nil) -> String {
        scene.animation = AnimationConfig(duration: duration, fps: fps, startTime: 0, endTime: duration,
                                          outputFormat: scene.animation?.outputFormat ?? "mp4", outputPath: nil)
        var parts: [String] = []
        if work.movesCamera {
            // キーは 0.5 秒ごと (編集しやすい数) にして、曲線 (Catmull-Rom) でなめらかにつなぐ
            let keys = cameraPath(work, eye: scene.camera.posVec, center: scene.camera.targetVec,
                                  floorY: floorHeight(scene), duration: duration, seed: seed,
                                  keysPerSecond: work.needsNoFloor ? 4 : 2)
            let rolls = work.needsNoFloor                                // 宙返りは「上」の向きも動かす
            scene.camera.animation = CameraAnimConfig(keyframes: keys.map {
                CameraKeyframe(time: $0.time, position: [$0.position.x, $0.position.y, $0.position.z],
                               target: [$0.target.x, $0.target.y, $0.target.z],
                               up: rolls ? [$0.up.x, $0.up.y, $0.up.z] : nil)
            }, interpolation: "catmullrom")
            parts.append(loc("カメラ: \(work.localizedName)"))
        }
        if spin ?? work.spinsObjects {
            var count = 0
            for i in scene.objects.indices where scene.objects[i].type != "plane" && scene.objects[i].visible != false {
                let r = AnimEval.transform(of: scene.objects[i], at: 0).rotation
                scene.objects[i].animation = ObjectAnimConfig(keyframes: [
                    ObjectKeyframe(time: 0, rotation: [r.x, r.y, r.z]),
                    ObjectKeyframe(time: duration, rotation: [r.x, r.y + 360, r.z]),
                ], interpolation: "linear")
                count += 1
            }
            parts.append(loc("物体 \(count) 個が回転"))
        }
        return parts.joined(separator: " / ") + String(format: loc(" (%.0f 秒)"), duration)
    }

    /// 床 (平面) を隠す (全方向の動きで、下から見上げたときに床が邪魔にならないように)。隠した数を返す
    @discardableResult
    static func hideFloors(_ scene: inout SceneFile) -> Int {
        var n = 0
        for i in scene.objects.indices where scene.objects[i].type == "plane" && scene.objects[i].visible != false {
            scene.objects[i].visible = false; n += 1
        }
        return n
    }

    /// 床 (plane) の高さ。カメラが床の下にもぐらないようにする
    static func floorHeight(_ scene: SceneFile) -> Double? {
        let ys = scene.objects.filter { $0.type == "plane" && $0.visible != false }
            .map { AnimEval.transform(of: $0, at: 0).position.y }
        return ys.max()
    }

    // MARK: - カメラの通り道
    struct Key { var time: Double; var position: Vec3; var target: Vec3; var up = Vec3(0, 1, 0) }

    /// eye = 今のカメラ位置, center = 注視点。キーは等間隔 (keysPerSecond 個 / 秒。最低 12 個)
    static func cameraPath(_ work: CameraWork, eye: Vec3, center: Vec3, floorY: Double?,
                           duration: Double, seed: UInt64? = nil, keysPerSecond: Double = 12) -> [Key] {
        let dx = eye.x - center.x, dz = eye.z - center.z
        let r0 = max(0.5, (dx * dx + dz * dz).squareRoot())
        let h0 = eye.y - center.y
        let a0 = atan2(dx, dz)
        let n = max(12, Int((duration * keysPerSecond).rounded()))
        let minY = work.needsNoFloor ? -Double.infinity : (floorY ?? -.infinity) + 0.12 * r0   // 床より少し上
        let dist0 = max(0.5, (eye - center).length)                 // 全方向の動きは注視点からの距離で回る
        let e0 = asin(max(-1, min(1, h0 / dist0)))                 // 今の仰角
        let cy = center.y

        // 「おまかせ」用の通り道 (角度・距離・高さ) を乱数で作る
        var rng = SplitMix(seed: seed ?? UInt64(Date().timeIntervalSince1970 * 1000))
        var way: [SIMD3<Double>] = []
        if work == .random {
            var a = a0
            let dir: Double = rng.next() < 0.5 ? -1 : 1
            way.append(SIMD3(a, r0, h0))
            for _ in 0..<5 {
                a += dir * (0.5 + rng.next() * 1.1)
                way.append(SIMD3(a, r0 * (0.55 + rng.next() * 0.85), r0 * (0.05 + rng.next() * 1.15)))
            }
        }

        func smooth(_ x: Double) -> Double { x * x * (3 - 2 * x) }
        func at(_ u: Double) -> (a: Double, r: Double, y: Double, ty: Double) {
            switch work {
            case .orbit, .orbitSpin, .spin:
                return (a0 + 2 * .pi * u, r0, cy + h0, cy)
            case .dynamic:
                // 速さに緩急 (sin で角度を前後にずらす)・2 回寄って離れる・上がって下がる
                let a = a0 + 2 * .pi * (u - 0.06 * sin(2 * .pi * u))
                let r = r0 * (1 - 0.35 * (1 - cos(4 * .pi * u)) / 2)
                let h = max(abs(h0), 0.3 * r0)
                let y = cy + h0 + h * 0.9 * sin(2 * .pi * u)
                return (a, r, y, cy + 0.12 * r0 * sin(2 * .pi * u))
            case .spiral:
                let s = smooth(u)
                let y = cy + r0 * (0.05 + 1.0 * s)
                return (a0 + 3 * .pi * u, r0 * (1.15 - 0.45 * s), y, cy)
            case .flyby:
                let s = 2 * u - 1                                           // -1 → 0 (最接近) → 1
                let h = max(abs(h0), 0.25 * r0)
                return (a0 + 1.4 * s, r0 * (0.5 + 0.9 * s * s), cy + h * (0.45 + 0.6 * s * s), cy)
            case .random:
                let p = catmullRom(way, u)
                return (p.x, max(0.35 * r0, p.y), cy + p.z, cy)
            case .sphere, .tumble:
                return (0, 0, 0, cy)                                     // 下の sphereKey で計算
            }
        }

        // 全方向: 横に 1 周しながら、縦にも 1 周 (宙返りは 2 周) して真上・真下を通る。
        // 真上を越えるとカメラが逆さになるので、「上」の向きも縦の回転に合わせて回す (向きが急に反転しない)
        func sphereKey(_ u: Double) -> Key {
            let turns: Double = work == .tumble ? 2 : 1
            let a = a0 + 2 * .pi * u
            let e = e0 + 2 * .pi * turns * u
            let d = work == .tumble ? dist0 * (1 - 0.25 * pow(sin(2 * .pi * u), 2)) : dist0
            let dir = Vec3(cos(e) * sin(a), sin(e), cos(e) * cos(a))
            let up = Vec3(-sin(e) * sin(a), cos(e), -sin(e) * cos(a))     // 縦の回転の進む向き = 画面の上
            return Key(time: duration * u, position: center + dir * d, target: center, up: up)
        }
        if work.needsNoFloor {
            return (0...n).map { sphereKey(Double($0) / Double(n)) }
        }
        return (0...n).map { k in
            let u = Double(k) / Double(n)
            let p = at(u)
            let pos = Vec3(center.x + p.r * sin(p.a), max(minY, p.y), center.z + p.r * cos(p.a))
            return Key(time: duration * u, position: pos, target: Vec3(center.x, p.ty, center.z))
        }
    }

    /// 点の列 pts を u ∈ [0,1] でなめらかにつなぐ (各点を必ず通る Catmull-Rom 曲線)
    static func catmullRom(_ pts: [SIMD3<Double>], _ u: Double) -> SIMD3<Double> {
        guard pts.count >= 2 else { return pts.first ?? .zero }
        let segs = Double(pts.count - 1)
        let x = min(max(u, 0), 1) * segs
        let i = min(Int(x), pts.count - 2)
        let t = x - Double(i)
        let p0 = pts[max(i - 1, 0)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[min(i + 2, pts.count - 1)]
        let t2 = t * t, t3 = t2 * t
        let a = 2 * p1
        let b = (p2 - p0) * t
        let c = (2 * p0 - 5 * p1 + 4 * p2 - p3) * t2
        let d = (3 * p1 - p0 - 3 * p2 + p3) * t3
        return 0.5 * (a + b + c + d)
    }

    /// 再現できる乱数 (同じ seed なら同じ動き)
    struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        /// 0 以上 1 未満
        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z = z ^ (z >> 31)
            return Double(z >> 11) / Double(1 << 53)
        }
    }
}
