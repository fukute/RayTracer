import Foundation
import simd

// =====================================================================
// SpaceBattle.swift — 宇宙戦闘シーンの自動生成 (アニメシーンの生成)
// ---------------------------------------------------------------------
// 守備側: 要塞星 (球 + 光る帯 + 傾いた 2 本の輪 + 尖塔)・ハンマーヘッド型の母艦 3 隻・デルタ翼の戦闘機 24 機
// 攻撃側: 円筒 + 大きなリングの巡洋艦 3 隻・前進翼の戦闘機 16 機
//   守備機は母艦のまわりを周回 → 順に飛び出して迎撃。攻撃機は巡洋艦の前から編隊で突入。
//   光弾 (撃つ瞬間だけ見える光の棒)・撃墜と爆発・星空・カメラのカット割り
//   (遠景 → 攻撃機の後ろに付くセルフビュー → 守備機の斜め後ろ → 巡洋艦の下から回り込んで要塞星へ)
//
// 船の形は SpaceBattleSpec.swift の設計図 (単位形状の部品の組み合わせ) から glTF (GLB) を作ります。
// example_scenes/make_space_battle.py が同じ手順・同じ乱数でサンプルを作ります。
//
// 【学習ポイント】
//   ・進む向き (速度) から機体の向き (ヨー・ピッチ) を求め、曲がる速さに応じて機体を傾ける (バンク)
//   ・カメラの「カット」は、ほぼ同じ時刻 (0.001 秒差) に 2 つのキーを置いて瞬間的に切り替える
//   ・見えなくしたい時間は大きさを 0.001 にする (光弾・爆発・撃墜)
// =====================================================================

enum SpaceBattle {

    // MARK: - 設計図
    struct MatSpec: Decodable {
        var name: String
        var color: [Double]
        var metallic: Double
        var roughness: Double
        var emissive: [Double]?
        var strength: Double?
    }
    struct PartSpec: Decodable {
        var k: String
        var m: Int
        var p: [Double]
        var s: [Double]
        var r: [Double]
        var t: Double?
    }
    struct ShipSpec: Decodable {
        var materials: [MatSpec]
        var parts: [PartSpec]
    }

    static let shipNames = ["d_fighter", "d_carrier", "d_fortress", "a_fighter", "a_cruiser"]

    /// 船の GLB を書き出す (folder/ships/*.glb)
    static func writeShips(to folder: URL) throws {
        let specs = try JSONDecoder().decode([String: ShipSpec].self, from: Data(SpaceBattleSpec.ships.utf8))
        let dir = folder.appendingPathComponent("ships")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in shipNames {
            guard let spec = specs[name] else { continue }
            try buildShip(name: name, spec).save(to: dir.appendingPathComponent(name + ".glb"))
        }
    }

    /// 部品を三角形にして、材質ごとのメッシュを持つ glTF にする
    static func buildShip(name: String, _ spec: ShipSpec) -> GLTFDocument {
        var per: [Int: MeshData] = [:]
        for p in spec.parts {
            let big = p.k == "sphere" && p.s[0] >= 5
            let d = big ? 32 : 10
            let unit: MeshData
            switch p.k {
            case "sphere": unit = Tessellator.sphere(r: 1, detail: d)
            case "box": unit = Tessellator.box(half: SIMD3(1, 1, 1))
            case "cyl": unit = Tessellator.cylinder(r: 1, h: 2, detail: d)
            case "cone": unit = Tessellator.cone(r: 1, h: 2, detail: d)
            case "torus": unit = Tessellator.torus(R: 1, r: Float(p.t ?? 0.25), detail: d)
            default: continue
            }
            let R3 = rotation(p.r)
            let s = SIMD3<Float>(Float(p.s[0]), Float(p.s[1]), Float(p.s[2]))
            let c = SIMD3<Float>(Float(p.p[0]), Float(p.p[1]), Float(p.p[2]))
            var m = unit
            m.positions = unit.positions.map { R3 * ($0 * s) + c }
            m.normals = unit.normals.map { n in
                let q = R3 * (n / s)
                let l = simd_length(q)
                return l > 0 ? q / l : n
            }
            per[p.m, default: MeshData()].append(m)
        }
        let doc = GLTFDocument()
        var mats: [[String: Any]] = []
        for m in spec.materials {
            var d: [String: Any] = ["name": m.name,
                                    "pbrMetallicRoughness": ["baseColorFactor": m.color + [1.0],
                                                             "metallicFactor": m.metallic,
                                                             "roughnessFactor": m.roughness] as [String: Any]]
            if let e = m.emissive {
                d["emissiveFactor"] = e
                d["extensions"] = ["KHR_materials_emissive_strength": ["emissiveStrength": m.strength ?? 1]]
                doc.addExtensionUsed("KHR_materials_emissive_strength", required: false)
            }
            mats.append(d)
        }
        doc.setArray("materials", mats)
        let root = doc.addNode(name: name, mesh: nil, translation: .zero, parent: nil)
        for k in per.keys.sorted() {
            guard let data = per[k], spec.materials.indices.contains(k) else { continue }
            let mesh = doc.addMesh(name: spec.materials[k].name, data: data, material: k)
            _ = doc.addNode(name: spec.materials[k].name, mesh: mesh, translation: .zero, parent: root)
        }
        return doc
    }

    /// 回転 [度] (R = Ry·Rx·Rz) の 3x3 行列
    static func rotation(_ e: [Double]) -> simd_float3x3 {
        let m = Transform(position: .zero, rotation: Vec3(e[0], e[1], e[2]), scale: Vec3(1, 1, 1)).matrix
        func c(_ v: SIMD4<Double>) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }
        return simd_float3x3(c(m.columns.0), c(m.columns.1), c(m.columns.2))
    }

    // MARK: - 動き (make_space_battle.py と同じ式)
    static let duration = 12.0, fps = 24.0, keyDt = 0.25
    static let carrierA = [-40.0, 0.0, 40.0], carrierY = [-4.0, 6.0, -2.0]
    static let cruiserX = [-24.0, 2.0, 26.0], cruiserY = [6.0, -4.0, 10.0]

    static func smooth(_ x: Double) -> Double { let v = max(0, min(1, x)); return v * v * (3 - 2 * v) }
    static func norm(_ v: Vec3) -> Vec3 { let l = v.length; return l > 0 ? v / l : v }

    static func carrierPos(_ j: Int, _ t: Double) -> Vec3 {
        let a = carrierA[j] * .pi / 180
        return Vec3(30 * sin(a), carrierY[j], 30 * cos(a) + 0.8 * t)
    }
    static func cruiserPos(_ i: Int, _ t: Double) -> Vec3 { Vec3(cruiserX[i], cruiserY[i], 110 - 4.5 * t) }

    /// 守備機: 母艦のまわりを周回 → 時刻 tb に飛び出して、敵の方へ蛇行しながら向かう
    static func defenderPos(_ j: Int, _ k: Int, _ t: Double) -> Vec3 {
        let c = carrierPos(j, t)
        let R = 7 + Double(k % 2) * 1.5, h = Double((k % 3) - 1) * 1.2
        let ph = 2 * .pi * Double(k) / 8 + 0.9 * t
        let orbit = c + Vec3(R * cos(ph), h, R * sin(ph))
        let tb = 2.2 + 0.12 * Double(j * 8 + k)
        if t <= tb { return orbit }
        let c0 = carrierPos(j, tb), ph0 = 2 * .pi * Double(k) / 8 + 0.9 * tb
        let start = c0 + Vec3(R * cos(ph0), h, R * sin(ph0))
        let goal = Vec3(c0.x * 0.6 + (Double(k % 4) - 1.5) * 6,
                        c0.y + (Double(k / 4) - 0.5) * 6 + 3 * sin(Double(k)), 70)
        let dir = norm(goal - start), side = norm(dir.cross(Vec3(0, 1, 0)))
        let u = t - tb
        let attack = start + dir * (11 * u) + side * (1.5 * sin(2.2 * u + Double(k)))
            + Vec3(0, 0.8 * sin(1.7 * u + 2 * Double(k)), 0)
        let s = smooth(u / 1.2)
        return orbit + (attack - orbit) * s
    }

    /// 攻撃機: 巡洋艦の前から編隊で、蛇行しながら要塞星へ突入
    static func attackerPos(_ m: Int, _ t: Double) -> Vec3 {
        let a0 = cruiserPos(m % 3, 0)
        let v = 7.0 + 0.3 * Double(m % 4)
        let off = Vec3((Double(m % 4) - 1.5) * 3.5, Double((m / 4) % 2) * 3 - 1.5, -8 - 2 * Double(m / 8))
        let fm = Double(m)
        return a0 + off + Vec3(2.0 * sin(1.3 * t + fm), 1.2 * sin(1.7 * t + 2 * fm), -v * t)
    }

    static func velocity(_ f: (Double) -> Vec3, _ t: Double) -> Vec3 {
        let e = 0.02
        return (f(min(duration + 1, t + e)) - f(t - e)) / (2 * e)
    }

    /// 進む向きから [ピッチ, ヨー, ロール] (度)。曲がる速さに応じて傾ける。ヨーは前の値とつなぐ
    static func heading(_ f: (Double) -> Vec3, _ t: Double, prev: [Double]?) -> [Double] {
        let v = norm(velocity(f, t))
        var yaw = atan2(v.x, v.z) * 180 / .pi
        let pitch = -asin(max(-1, min(1, v.y))) * 180 / .pi
        let v2 = norm(velocity(f, t + 0.15))
        let y2 = atan2(v2.x, v2.z) * 180 / .pi
        var dy = (y2 - yaw + 540).truncatingRemainder(dividingBy: 360)
        if dy < 0 { dy += 360 }
        dy -= 180
        let roll = max(-55, min(55, -dy * 6))
        if let p = prev {
            while yaw - p[1] > 180 { yaw -= 360 }
            while yaw - p[1] < -180 { yaw += 360 }
        }
        return [pitch, yaw, roll]
    }

    static func r4(_ x: Double) -> Double { (x * 10000).rounded() / 10000 }
    static func r4(_ v: Vec3) -> [Double] { [r4(v.x), r4(v.y), r4(v.z)] }
    static func r4(_ a: [Double]) -> [Double] { a.map { r4($0) } }

    static func shipKeys(_ f: (Double) -> Vec3, kill: Double?) -> [[String: Any]] {
        var keys: [[String: Any]] = []
        var prev: [Double]? = nil
        let n = Int((duration / keyDt).rounded())
        for k in 0...n {
            let t = Double(k) * keyDt
            let rot = heading(f, t, prev: prev)
            prev = rot
            keys.append(["time": r4(t), "position": r4(f(t)), "rotation": r4(rot)])
        }
        if let kill = kill {          // 撃墜: その時刻で見えなくなる (大きさ 0)
            var sk: [(Double, [Double])] = [(0, [1, 1, 1]), (r4(kill - 0.1), [1, 1, 1]), (r4(kill - 0.05), [1, 1, 1]),
                                            (r4(kill), [0.001, 0.001, 0.001])]
            for i in keys.indices {
                if let tt = keys[i]["time"] as? Double, let j = sk.firstIndex(where: { $0.0 == tt }) {
                    keys[i]["scale"] = sk[j].1
                    sk.remove(at: j)
                }
            }
            keys += sk.map { ["time": $0.0, "scale": $0.1] as [String: Any] }
            keys.sort { ($0["time"] as? Double ?? 0) < ($1["time"] as? Double ?? 0) }
        }
        return keys
    }

    /// Y 軸を方向 d に向ける回転 [度]
    static func aimEuler(_ d: Vec3) -> [Double] {
        let n = norm(d)
        let a = acos(max(-1, min(1, n.y))) * 180 / .pi
        let b = a > 1e-6 ? atan2(n.x, n.z) * 180 / .pi : 0
        return [a, b, 0]
    }

    // MARK: - カメラのカット割り
    static let shots = [0.0, 3.2, 6.4, 8.8, duration]

    static func cameraAt(_ t: Double) -> (pos: Vec3, target: Vec3) {
        if t < shots[1] {             // 1) 遠景: 攻撃艦隊の後ろから、前方の要塞星へ
            let u = t / shots[1]
            let a = Vec3(70, 18, 150), b = Vec3(40, 10, 128)
            return (a + (b - a) * smooth(u), Vec3(0, 4, 100) + (Vec3(0, 2, 80) - Vec3(0, 4, 100)) * u)
        }
        if t < shots[2] {             // 2) 攻撃機の後ろに付くカメラ (セルフビュー)
            let f: (Double) -> Vec3 = { attackerPos(1, $0) }
            let p = f(t), fw = norm(velocity(f, t))
            return (p + fw * -3.2 + Vec3(0, 0.9, 0), p + fw * 14)
        }
        if t < shots[3] {             // 3) 迎え撃つ守備機の斜め後ろ
            let f: (Double) -> Vec3 = { defenderPos(1, 2, $0) }
            let p = f(t), fw = norm(velocity(f, t)), side = norm(fw.cross(Vec3(0, 1, 0)))
            return (p + fw * -5.5 + side * 2.2 + Vec3(0, 1.3, 0), p + fw * 12)
        }
        // 4) 巡洋艦の下から回り込み、要塞星を見せる
        let u = (t - shots[3]) / (duration - shots[3])
        let c = cruiserPos(1, t), a = (-60 + 100 * smooth(u)) * .pi / 180
        return (c + Vec3(18 * sin(a), -5 + 3 * u, 18 * cos(a)), c + (Vec3(0, 0, 0) - c) * smooth(u))
    }

    static func cameraKeys() -> [[String: Any]] {
        var keys: [[String: Any]] = []
        for s in 0..<(shots.count - 1) {
            let a = shots[s], b = shots[s + 1]
            let last = s == shots.count - 2
            let n = max(2, Int(((b - a) * 12).rounded()))           // 1/12 秒ごと
            var times = (0..<n).map { a + (b - a) * Double($0) / Double(n) }
            times.append(last ? b : b - 0.001)                       // カットの直前まで
            for t in times {
                let c = cameraAt(t)
                keys.append(["time": r4(t), "position": r4(c.pos), "target": r4(c.target)])
            }
        }
        return keys
    }

    // MARK: - シーン全体
    static func makeScene(seed: UInt64 = 7) -> [String: Any] {
        var rng = CameraWork.SplitMix(seed: seed)
        var objs: [[String: Any]] = []
        let materials: [String: Any] = [
            "ship": ["type": "pbr", "albedo": [0.6, 0.6, 0.6], "metallic": 0.3, "roughness": 0.5] as [String: Any],
            "bolt_red": ["type": "emissive", "emission": [1.0, 0.12, 0.06], "emissionStrength": 12] as [String: Any],
            "bolt_cyan": ["type": "emissive", "emission": [0.25, 0.9, 1.0], "emissionStrength": 12] as [String: Any],
            "blast": ["type": "emissive", "emission": [1.0, 0.55, 0.15], "emissionStrength": 10] as [String: Any],
            "star": ["type": "emissive", "emission": [1.0, 0.97, 0.9], "emissionStrength": 6] as [String: Any],
        ]
        func ship(_ name: String, _ file: String, _ keys: [[String: Any]]) {
            objs.append(["type": "mesh", "name": name, "material": "ship",
                         "mesh": ["file": "ships/\(file).glb", "useFileMaterials": true] as [String: Any],
                         "transform": ["position": keys[0]["position"] ?? [0, 0, 0],
                                       "rotation": keys[0]["rotation"] ?? [0, 0, 0], "scale": [1, 1, 1]] as [String: Any],
                         "animation": ["interpolation": "catmullrom", "keyframes": keys] as [String: Any]])
        }
        // 守備側
        objs.append(["type": "mesh", "name": loc("守護星"), "material": "ship",
                     "mesh": ["file": "ships/d_fortress.glb", "useFileMaterials": true] as [String: Any],
                     "transform": ["position": [0, 0, 0], "rotation": [8, 0, 0], "scale": [1, 1, 1]] as [String: Any],
                     "animation": ["interpolation": "linear", "keyframes": [
                        ["time": 0, "rotation": [8, 0, 0]] as [String: Any],
                        ["time": duration, "rotation": [8, 18, 0]] as [String: Any]]] as [String: Any]])
        let halfSteps = Int(duration / 0.5)
        for j in 0..<3 {
            let keys: [[String: Any]] = (0...halfSteps).map { s in
                let t = Double(s) * 0.5
                return ["time": r4(t), "position": r4(carrierPos(j, t)), "rotation": [0.0, 0.0, Double(j - 1) * 4]]
            }
            ship(loc("守備母艦\(j + 1)"), "d_carrier", keys)
        }
        let killsD: [(j: Int, k: Int, t: Double)] = [(1, 1, 6.6), (0, 3, 9.5)]     // 撃墜される守備機
        let killsA: [(m: Int, t: Double)] = [(5, 5.8), (11, 7.4)]                   // 撃墜される攻撃機
        func killD(_ j: Int, _ k: Int) -> Double? { killsD.first { $0.j == j && $0.k == k }?.t }
        func killA(_ m: Int) -> Double? { killsA.first { $0.m == m }?.t }
        for j in 0..<3 {
            for k in 0..<8 {
                ship(loc("守備機\(j + 1)-\(k + 1)"), "d_fighter", shipKeys({ defenderPos(j, k, $0) }, kill: killD(j, k)))
            }
        }
        // 攻撃側
        for i in 0..<3 {
            let keys: [[String: Any]] = (0...halfSteps).map { s in
                let t = Double(s) * 0.5
                return ["time": r4(t), "position": r4(cruiserPos(i, t)), "rotation": [0.0, 180.0, Double(i - 1) * -5]]
            }
            ship(loc("攻撃巡洋艦\(i + 1)"), "a_cruiser", keys)
        }
        for m in 0..<16 {
            ship(loc("攻撃機\(m + 1)"), "a_fighter", shipKeys({ attackerPos(m, $0) }, kill: killA(m)))
        }

        // 光弾 (撃つ瞬間だけ見える細い光の棒)
        var shotList: [(mat: String, f: (Double) -> Vec3, t: Double)] = []
        for j in 0..<3 {
            for k in 0..<8 {
                let tb = 2.2 + 0.12 * Double(j * 8 + k)
                var t = tb + 1.0 + rng.next() * 0.8
                while t < duration - 0.5 && shotList.count < 60 {
                    if let kill = killD(j, k), t >= kill - 0.1 {} else {
                        shotList.append(("bolt_red", { defenderPos(j, k, $0) }, t))
                    }
                    t += 1.4 + rng.next() * 1.6
                }
            }
        }
        for m in 0..<16 {
            var t = 3.5 + rng.next() * 1.2
            while t < duration - 0.5 {
                if let kill = killA(m), t >= kill - 0.1 {} else {
                    shotList.append(("bolt_cyan", { attackerPos(m, $0) }, t))
                }
                t += 1.3 + rng.next() * 1.5
            }
        }
        let hide = [0.001, 0.001, 0.001], show = [1.0, 1.0, 1.0]
        for (n, sh) in shotList.enumerated() {
            let p = sh.f(sh.t), d = norm(velocity(sh.f, sh.t))
            let start = p + d * 1.6, end = start + d * 22
            objs.append(["type": "cylinder", "name": loc("光弾\(n + 1)"), "material": sh.mat, "radius": 0.06, "height": 2.2,
                         "transform": ["position": r4(start), "rotation": r4(aimEuler(d)), "scale": hide] as [String: Any],
                         "animation": ["interpolation": "linear", "keyframes": [
                            ["time": 0, "position": r4(start), "scale": hide] as [String: Any],
                            ["time": r4(sh.t - 0.01), "position": r4(start), "scale": hide] as [String: Any],
                            ["time": r4(sh.t), "position": r4(start), "scale": show] as [String: Any],
                            ["time": r4(sh.t + 0.36), "position": r4(end), "scale": show] as [String: Any],
                            ["time": r4(sh.t + 0.37), "position": r4(end), "scale": hide] as [String: Any]]] as [String: Any]])
        }
        // 爆発 (撃墜の位置で光の球がふくらんで消える)
        let booms: [(Vec3, Double)] = killsD.map { (defenderPos($0.j, $0.k, $0.t), $0.t) } + killsA.map { (attackerPos($0.m, $0.t), $0.t) }
        for (n, b) in booms.enumerated() {
            objs.append(["type": "sphere", "name": loc("爆発\(n + 1)"), "material": "blast", "radius": 1.0,
                         "transform": ["position": r4(b.0), "scale": hide] as [String: Any],
                         "animation": ["interpolation": "smooth", "keyframes": [
                            ["time": 0, "scale": hide] as [String: Any],
                            ["time": r4(b.1 - 0.01), "scale": hide] as [String: Any],
                            ["time": r4(b.1 + 0.15), "scale": [1.6, 1.6, 1.6]] as [String: Any],
                            ["time": r4(b.1 + 0.6), "scale": [2.8, 2.8, 2.8]] as [String: Any],
                            ["time": r4(b.1 + 0.9), "scale": hide] as [String: Any]]] as [String: Any]])
        }
        // 星空 (遠くの小さな光の点)
        for n in 0..<140 {
            let z = rng.next() * 2 - 1, a = rng.next() * 2 * .pi, r = (1 - z * z).squareRoot()
            let p = Vec3(r * cos(a), z, r * sin(a)) * 420
            let radius = ((0.5 + rng.next() * 0.9) * 1000).rounded() / 1000
            objs.append(["type": "sphere", "name": loc("星\(n + 1)"), "material": "star", "radius": radius,
                         "transform": ["position": r4(p)] as [String: Any]])
        }

        let cam = cameraKeys()
        return [
            "settings": ["width": 1280, "height": 540, "samplesPerPixel": 48, "maxDepth": 6, "gamma": 2.2,
                         "toneMapping": "aces"] as [String: Any],
            "camera": ["position": cam[0]["position"] ?? [0, 0, 0], "target": cam[0]["target"] ?? [0, 0, 0],
                       "up": [0, 1, 0], "fov": 48, "aperture": 0,
                       "animation": ["interpolation": "linear", "keyframes": cam] as [String: Any]] as [String: Any],
            "lights": [
                ["type": "ambient", "color": [0.35, 0.4, 0.6], "intensity": 0.12, "castShadows": false] as [String: Any],
                ["type": "directional", "position": [60, 40, 120], "direction": [-0.35, -0.3, -0.89],
                 "color": [1.0, 0.95, 0.88], "intensity": 3.0, "radius": 0.02, "castShadows": true] as [String: Any]],
            "materials": materials,
            "objects": objs,
            "animation": ["duration": duration, "fps": fps, "startTime": 0, "endTime": duration,
                          "outputFormat": "mp4"] as [String: Any],
            "skybox": ["type": "gradient", "topColor": [0.004, 0.006, 0.02], "bottomColor": [0.0, 0.0, 0.004],
                       "intensity": 1.0, "lightScale": 0.0, "fogDensity": 0.0] as [String: Any],
        ]
    }

    /// folder に ships/*.glb と space_battle.json を書き、JSON の場所を返す
    @discardableResult
    static func generate(into folder: URL, seed: UInt64 = 7) throws -> URL {
        try writeShips(to: folder)
        let scene = makeScene(seed: seed)
        let data = try JSONSerialization.data(withJSONObject: scene, options: [.prettyPrinted, .sortedKeys])
        _ = try JSONDecoder().decode(SceneFile.self, from: data)        // 読み込めることを確かめる
        let url = folder.appendingPathComponent("space_battle.json")
        try data.write(to: url)
        return url
    }
}
