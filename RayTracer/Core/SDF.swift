import Foundation
import simd

// =====================================================================
// SDF.swift  — 符号付き距離関数 (Signed Distance Function) による立体
// ---------------------------------------------------------------------
// 【学習ポイント】SDF とは
//   「空間のある点 p から、物体の表面までの距離」を返す関数 f(p) のこと。
//     f(p) > 0 … 物体の外側 (値は表面までの最短距離以下)
//     f(p) = 0 … 表面そのもの
//     f(p) < 0 … 物体の内側
//   球なら f(p) = |p| - 半径。とても単純です。
//
// 【なぜ SDF だと嬉しいか】
//   1) 合成演算が「数式の足し引き」だけで書ける
//        和   (union)     : min(a, b)
//        積   (intersect) : max(a, b)
//        差   (subtract)  : max(a, -b)
//        なめらかな和     : smin(a, b, k)  ← 2つの形が溶けて繋がる
//   2) 変形も「点 p を先に動かしてから f を呼ぶ」だけ
//        ねじれ (twist)   : 高さに応じて p を回転させてから f(p')
//        曲げ (bend)      : 位置に応じて p を回転させてから f(p')
//
// 【描画方法: スフィアトレーシング】
//   レイ上の点 p で f(p) = d を調べると、「半径 d の球の中には何も無い」と分かる。
//   だからレイ方向に d だけ安全に進める。これを f(p) ≒ 0 になるまで繰り返す。
//   表面の法線は、f の勾配 (数値微分) で求める。
//   ねじれなどの変形で f が「距離」として不正確になると進みすぎるので、
//   stepScale (<1) で歩幅を小さくして安全側に倒す。
// =====================================================================

typealias SDFFunc = (Vec3) -> Double

enum SDFBuilder {

    /// 式の木 (SDFNode) を、実際に計算できるクロージャへ変換する。
    /// 子が先に変換され、親のクロージャが子のクロージャを呼ぶ入れ子構造になる。
    static func compile(_ n: SDFNode) -> SDFFunc {
        let kids: [SDFFunc] = (n.children ?? []).map { compile($0) }
        let k = n.k ?? 0
        let empty: SDFFunc = { _ in 1e9 }         // 子が足りないときは「何も無い空間」

        switch n.type {

        // ---------------- 基本図形 ----------------
        case "sphere":
            let r = n.radius ?? 1
            return { p in p.length - r }

        case "box", "roundbox":
            let half = v3(n.size, Vec3(2, 2, 2)) / 2
            let rd = n.round ?? (n.type == "roundbox" ? 0.1 : 0)   // 角の丸み
            let b = half - Vec3(repeating: rd)
            return { p in
                let q = Vec3(abs(p.x), abs(p.y), abs(p.z)) - b
                let outside = Vec3(max(q.x, 0), max(q.y, 0), max(q.z, 0)).length
                return outside + min(max(q.x, max(q.y, q.z)), 0) - rd
            }

        case "torus":                                  // 軸は Y
            let R = n.radius ?? 1, r = n.innerRadius ?? 0.3
            return { p in hypot(hypot(p.x, p.z) - R, p.y) - r }

        case "cylinder":                               // 軸は Y
            let r = n.radius ?? 1, h = (n.height ?? 2) / 2
            return { p in
                let dx = hypot(p.x, p.z) - r, dy = abs(p.y) - h
                return min(max(dx, dy), 0) + hypot(max(dx, 0), max(dy, 0))
            }

        case "plane":                                  // y=0 より下が内側 (半空間)
            return { p in p.y }

        // ---------------- 合成演算 ----------------
        case "union":
            if kids.isEmpty { return empty }
            return { p in
                var d = Double.infinity
                for f in kids { d = min(d, f(p)) }
                return d
            }

        case "intersect":
            if kids.isEmpty { return empty }
            return { p in
                var d = -Double.infinity
                for f in kids { d = max(d, f(p)) }
                return d
            }

        case "subtract":                               // 最初の子から、残りの子を引く
            if kids.isEmpty { return empty }
            return { p in
                var d = kids[0](p)
                for f in kids.dropFirst() { d = max(d, -f(p)) }
                return d
            }

        case "smoothunion":                            // なめらかに溶けて繋がる和
            if kids.isEmpty { return empty }
            let kk = max(k, 1e-6)
            return { p in
                var d = kids[0](p)
                for f in kids.dropFirst() { d = smin(d, f(p), kk) }
                return d
            }

        case "smoothsubtract":                         // 切り口を丸めた差
            if kids.isEmpty { return empty }
            let kk = max(k, 1e-6)
            return { p in
                var d = kids[0](p)
                for f in kids.dropFirst() { d = -smin(-d, f(p), kk) }
                return d
            }

        // ---------------- 変形 (点 p を動かしてから子を呼ぶ) ----------------
        case "twist":
            guard let f = kids.first else { return empty }
            let degPerUnit = k * .pi / 180
            let axis = axisIndex(n.axis)
            return { p in
                // 軸に沿った位置 c に比例した角度だけ、軸に垂直な面内で回転する
                let c = p[axis]
                let cs = cos(degPerUnit * c), sn = sin(degPerUnit * c)
                switch axis {
                case 0:  return f(Vec3(p.x, cs * p.y - sn * p.z, sn * p.y + cs * p.z))
                case 1:  return f(Vec3(cs * p.x - sn * p.z, p.y, sn * p.x + cs * p.z))
                default: return f(Vec3(cs * p.x - sn * p.y, sn * p.x + cs * p.y, p.z))
                }
            }

        case "bend":                                   // X 方向に進むほど XY 面内で回転 → 弓なりに曲がる
            guard let f = kids.first else { return empty }
            let degPerUnit = k * .pi / 180
            return { p in
                let cs = cos(degPerUnit * p.x), sn = sin(degPerUnit * p.x)
                return f(Vec3(cs * p.x - sn * p.y, sn * p.x + cs * p.y, p.z))
            }

        case "translate":
            guard let f = kids.first else { return empty }
            let off = v3(n.position, .zero)
            return { p in f(p - off) }

        case "rotate":                                 // 度。物体を回す = 点を逆向きに回す
            guard let f = kids.first else { return empty }
            let inv = Transform(position: .zero, rotation: v3(n.rotation, .zero), scale: Vec3(1, 1, 1)).inverseMatrix
            return { p in f(transformPoint(p, by: inv)) }

        case "scale":                                  // 一様拡大 (k 倍)。距離も k 倍に戻す
            guard let f = kids.first else { return empty }
            let s = k == 0 ? 1 : k
            return { p in f(p / s) * s }

        case "shell":                                  // 中空にして、厚み k の殻だけ残す
            guard let f = kids.first else { return empty }
            return { p in abs(f(p)) - k }

        default:
            print("⚠️ Unknown SDF node: \(n.type)")
            return empty
        }
    }

    /// 2つの距離のなめらかな最小値 (多項式 smin)。k が大きいほど広く溶け合う。
    private static func smin(_ a: Double, _ b: Double, _ k: Double) -> Double {
        let h = max(k - abs(a - b), 0) / k
        return min(a, b) - h * h * k * 0.25
    }

    private static func axisIndex(_ s: String?) -> Int {
        switch s?.lowercased() { case "x": return 0; case "z": return 2; default: return 1 }
    }

    private static func v3(_ a: [Double]?, _ d: Vec3) -> Vec3 {
        guard let a = a, a.count >= 3 else { return d }
        return Vec3(a[0], a[1], a[2])
    }
}

// MARK: - SDFObject (スフィアトレーシングで描画)
final class SDFObject: Hittable {
    let f: SDFFunc                  // GPU 用のポリゴン化で読む
    let half: Vec3          // 描画範囲 (中心原点の箱) の半サイズ
    private let stepScale: Double
    private let material: Material

    init(root: SDFNode, half: Vec3, stepScale: Double, material: Material) {
        self.f = SDFBuilder.compile(root)
        self.half = half
        self.stepScale = max(0.05, min(stepScale, 1.0))
        self.material = material
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        // 1) レイを描画範囲の箱 (AABB) で切り取る。箱の外は調べない
        var t0 = -Double.infinity, t1 = Double.infinity
        for i in 0..<3 {
            let d = ray.direction[i], o = ray.origin[i]
            if abs(d) < 1e-12 {
                if o < -half[i] || o > half[i] { return nil }
                continue
            }
            var a = (-half[i] - o) / d, b = (half[i] - o) / d
            if a > b { swap(&a, &b) }
            t0 = max(t0, a); t1 = min(t1, b)
        }
        if t0 > t1 { return nil }

        // 2) スフィアトレーシング: 距離 d だけ進める → 繰り返す
        let dirLen = ray.direction.length          // t の単位 = 方向ベクトルの長さ
        var t = max(t0, tMin)
        let tEnd = min(t1, tMax)
        var steps = 0
        while t <= tEnd && steps < 320 {
            let p = ray.at(t)
            let d = f(p)
            if d < 2e-5 {                          // 表面に十分近い → 命中
                let n = normal(at: p)
                var rec = HitRecord(t: t, point: p, normal: n, u: 0, v: 0, frontFace: true, material: material)
                rec.setFaceNormal(ray: ray, outwardNormal: n)
                rec.u = 0.5 + atan2(p.z, p.x) / (2 * .pi)
                rec.v = 0.5 - asin(max(-1, min(1, p.y / max(p.length, 1e-9)))) / .pi
                return rec
            }
            t += d * stepScale / dirLen
            steps += 1
        }
        return nil
    }

    /// 法線 = 距離関数の勾配 (中心差分)。表面で f が一番増える向き = 外向き。
    private func normal(at p: Vec3) -> Vec3 {
        let h = 5e-4
        let n = Vec3(f(p + Vec3(h, 0, 0)) - f(p - Vec3(h, 0, 0)),
                     f(p + Vec3(0, h, 0)) - f(p - Vec3(0, h, 0)),
                     f(p + Vec3(0, 0, h)) - f(p - Vec3(0, 0, h)))
        let len = n.length
        return len > 1e-12 ? n / len : Vec3(0, 1, 0)
    }

    func boundingBox() -> AABB? { AABB(min: -half, max: half) }
}
