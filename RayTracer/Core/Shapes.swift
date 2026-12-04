import Foundation
import simd

// =====================================================================
// Shapes.swift
// ---------------------------------------------------------------------
// 三角形と、それを使った応用形状 (シェルピンスキーのピラミッド / 枠だけの立方体)。
//
// 【学習ポイント】
//   ・三角形との交差判定は「Möller–Trumbore 法」が定番です。
//       レイ  P(t) = O + t·D   と三角形 (A,B,C) の交点を、
//       重心座標 (u, v) と距離 t を同時に解く連立方程式で求めます。
//   ・シェルピンスキーのピラミッドは「正四面体の各頂点側に半分の大きさの
//       正四面体を4つ置く」を繰り返すフラクタルです (再帰)。
//   ・小さな部品が大量にあるので BVH (BVHNode) でまとめて高速化します。
// =====================================================================

// MARK: - Triangle
final class Triangle: Hittable {
    let a: Vec3, b: Vec3, c: Vec3
    let normal: Vec3           // 面の法線 (外向き)
    let material: Material

    /// - Parameter outwardFrom: この点から見て「外側」を向くように法線を決める (立体の中心など)
    init(_ a: Vec3, _ b: Vec3, _ c: Vec3, material: Material, outwardFrom: Vec3? = nil) {
        self.a = a; self.b = b; self.c = c
        self.material = material
        var n = (b - a).cross(c - a).normalized
        if let o = outwardFrom, n.dot((a + b + c) / 3 - o) < 0 { n = -n }
        self.normal = n
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        let e1 = b - a, e2 = c - a
        let p = ray.direction.cross(e2)
        let det = e1.dot(p)
        if abs(det) < 1e-12 { return nil }          // レイが三角形と平行
        let inv = 1.0 / det
        let s = ray.origin - a
        let u = s.dot(p) * inv                       // 重心座標 u
        if u < 0 || u > 1 { return nil }
        let q = s.cross(e1)
        let v = ray.direction.dot(q) * inv           // 重心座標 v
        if v < 0 || u + v > 1 { return nil }
        let t = e2.dot(q) * inv                      // 交点までの距離
        if t < tMin || t > tMax { return nil }

        var rec = HitRecord(t: t, point: ray.at(t), normal: normal,
                            u: u, v: v, frontFace: true, material: material)
        rec.setFaceNormal(ray: ray, outwardNormal: normal)
        return rec
    }

    func boundingBox() -> AABB? {
        let pad = Vec3(repeating: 1e-4)             // 平らな三角形でも体積を持たせる
        let lo = Vec3(Swift.min(a.x, b.x, c.x), Swift.min(a.y, b.y, c.y), Swift.min(a.z, b.z, c.z))
        let hi = Vec3(Swift.max(a.x, b.x, c.x), Swift.max(a.y, b.y, c.y), Swift.max(a.z, b.z, c.z))
        return AABB(min: lo - pad, max: hi + pad)
    }
}

// MARK: - Shape builders
enum ShapeBuilder {

    /// 正四面体の頂点 (底面は y=0 で原点中心、頂点が上)。edge = 1辺の長さ
    static func tetraVertices(edge e: Double) -> [Vec3] {
        let R = e / 3.0.squareRoot()                 // 底面の外接円半径
        let H = e * (2.0 / 3.0).squareRoot()         // 高さ
        return [Vec3(R, 0, 0),
                Vec3(-R / 2, 0,  R * 3.0.squareRoot() / 2),
                Vec3(-R / 2, 0, -R * 3.0.squareRoot() / 2),
                Vec3(0, H, 0)]
    }

    /// シェルピンスキーのピラミッド。levels=0 なら普通の正四面体。
    /// 三角形の数は 4 × 4^levels (levels=3 で 256 枚)。
    static func sierpinski(edge: Double, levels: Int, material: Material) -> Hittable {
        var tris: [Hittable] = []
        func recurse(_ v: [Vec3], _ level: Int) {
            if level == 0 {
                let center = (v[0] + v[1] + v[2] + v[3]) / 4
                for f in [[0, 1, 2], [0, 1, 3], [1, 2, 3], [0, 2, 3]] {
                    tris.append(Triangle(v[f[0]], v[f[1]], v[f[2]], material: material, outwardFrom: center))
                }
                return
            }
            // 各頂点 i について「頂点 i と、i から他の頂点への中点3つ」で小さな四面体を作る
            for i in 0..<4 {
                var sub: [Vec3] = []
                for j in 0..<4 { sub.append(i == j ? v[i] : (v[i] + v[j]) / 2) }
                recurse(sub, level - 1)
            }
        }
        recurse(tetraVertices(edge: edge), max(0, min(levels, 5)))
        return tris.count == 1 ? tris[0] : BVHNode(tris)
    }

    /// 枠だけの立方体: 12本の棒 + 8個の角の球。size = 1辺、bar = 棒の太さ(半分)
    static func cubeFrame(size: Double, bar: Double, material: Material) -> Hittable {
        let h = size / 2
        var parts: [Hittable] = []
        for sx in [-1.0, 1.0] { for sy in [-1.0, 1.0] { for sz in [-1.0, 1.0] {
            parts.append(Sphere(center: Vec3(sx * h, sy * h, sz * h), radius: bar * 1.3, material: material))
        }}}
        for s1 in [-1.0, 1.0] { for s2 in [-1.0, 1.0] {
            // X方向の棒 / Y方向の棒 / Z方向の棒
            parts.append(Box(min: Vec3(-h, s1 * h - bar, s2 * h - bar), max: Vec3(h, s1 * h + bar, s2 * h + bar), material: material))
            parts.append(Box(min: Vec3(s1 * h - bar, -h, s2 * h - bar), max: Vec3(s1 * h + bar, h, s2 * h + bar), material: material))
            parts.append(Box(min: Vec3(s1 * h - bar, s2 * h - bar, -h), max: Vec3(s1 * h + bar, s2 * h + bar, h), material: material))
        }}
        return BVHNode(parts)
    }
}

// MARK: - HoledCube (球でくり抜いた立方体: CSG)
// 【学習ポイント】CSG (Constructive Solid Geometry) = 形の足し算・引き算
//   立体 = (立方体 ∩ 大きな球) − (各面の中央にある6個の球)
//   「角が丸く、各面に丸い穴が開いた立方体」になります。
//
//   交差判定の考え方:
//     レイと各プリミティブ (箱の6面・大きな球・穴の球) の交点候補を全部集め、
//     手前から順に「その点を境に 立体の内/外 が切り替わるか」を調べる。
//     最初に切り替わる点が、立体の表面との交点です。
final class HoledCube: Hittable {
    let half: Double            // 立方体の半分の長さ
    let bigR: Double            // 角を丸める大きな球の半径
    let holeR: Double           // 穴の球の半径
    let holeDist: Double        // 穴の球の中心の、立方体中心からの距離
    let material: Material
    let holes: [Vec3]

    init(size: Double, holeRadius: Double, material: Material) {
        half = size / 2
        bigR = size * 0.80                      // 角(√3/2 ≒ 0.87)を少し削る
        holeR = holeRadius
        holeDist = half + holeRadius * 0.45     // 面から少し外に中心を置く → 面上の穴の半径は約 0.89·holeR
        self.material = material
        var h: [Vec3] = []
        for s in [-1.0, 1.0] {
            h.append(Vec3(s * holeDist, 0, 0)); h.append(Vec3(0, s * holeDist, 0)); h.append(Vec3(0, 0, s * holeDist))
        }
        holes = h
    }

    /// 点 p が立体の内側か
    private func inside(_ p: Vec3) -> Bool {
        if abs(p.x) > half || abs(p.y) > half || abs(p.z) > half { return false }
        if p.lengthSquared > bigR * bigR { return false }
        for c in holes where (p - c).lengthSquared < holeR * holeR { return false }
        return true
    }

    /// レイと球の交点 t を (t, 外向き法線の向き) で追加する。insideOut=true なら法線を球の内向きにする
    private func sphereCandidates(_ ray: Ray, center: Vec3, r: Double, flip: Bool, into out: inout [(Double, Vec3)]) {
        let oc = ray.origin - center
        let a = ray.direction.lengthSquared
        let hb = oc.dot(ray.direction)
        let c = oc.lengthSquared - r * r
        let disc = hb * hb - a * c
        guard disc > 0 else { return }
        let sq = disc.squareRoot()
        for t in [(-hb - sq) / a, (-hb + sq) / a] {
            let n = (ray.at(t) - center).normalized
            out.append((t, flip ? -n : n))       // 穴の球は「穴の中心向き」が立体の外向き
        }
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        var cands: [(Double, Vec3)] = []
        // 箱の6面
        for axis in 0..<3 where abs(ray.direction[axis]) > 1e-12 {
            for s in [-1.0, 1.0] {
                let t = (s * half - ray.origin[axis]) / ray.direction[axis]
                var n = Vec3.zero; n[axis] = s
                cands.append((t, n))
            }
        }
        sphereCandidates(ray, center: .zero, r: bigR, flip: false, into: &cands)
        for c in holes { sphereCandidates(ray, center: c, r: holeR, flip: true, into: &cands) }

        let d = 1e-5
        for (t, n) in cands.filter({ $0.0 > tMin && $0.0 < tMax }).sorted(by: { $0.0 < $1.0 }) {
            // t の前後で 内/外 が変わる点だけが本当の表面
            if inside(ray.at(t - d)) != inside(ray.at(t + d)) {
                let p = ray.at(t)
                let u = 0.5 + atan2(p.z, p.x) / (2 * .pi)
                let v = 0.5 - asin(Swift.max(-1, Swift.min(1, p.y / Swift.max(p.length, 1e-9)))) / .pi
                var rec = HitRecord(t: t, point: p, normal: n, u: u, v: v, frontFace: true, material: material)
                rec.setFaceNormal(ray: ray, outwardNormal: n)
                return rec
            }
        }
        return nil
    }

    func boundingBox() -> AABB? {
        let h = Vec3(repeating: half + 1e-4)
        return AABB(min: -h, max: h)
    }
}

extension ShapeBuilder {
    /// 歯車風: トーラスの外周に小さな歯 (箱) を並べる。teeth = 歯の数
    static func gear(radius R: Double, tube r: Double, teeth: Int, material: Material) -> Hittable {
        var parts: [Hittable] = [Torus(center: .zero, majorR: R, minorR: r, material: material)]
        let n = Swift.max(6, teeth)
        let rim = R + r * 0.85
        let width = 2 * .pi * rim / Double(n) * 0.45          // 歯の幅 (隙間と同じくらい)
        for k in 0..<n {
            let a = 2 * .pi * Double(k) / Double(n)
            let box = Box(min: Vec3(-r * 0.30, -r * 0.95, -width / 2), max: Vec3(r * 0.30, r * 0.95, width / 2), material: material)
            // 箱の X 軸が外向きになるよう Y 軸まわりに回す
            let t = Transform(position: Vec3(cos(a) * rim, 0, sin(a) * rim),
                              rotation: Vec3(0, -a * 180 / .pi, 0), scale: Vec3(1, 1, 1))
            parts.append(TransformedObject(box, transform: t))
        }
        return BVHNode(parts)
    }
}
