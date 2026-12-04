import Foundation
import simd

// =====================================================================
// GLTFPrimitives.swift  — 基本図形のポリゴン生成と、自由変形 (FFD) の計算
// ---------------------------------------------------------------------
// 【学習ポイント 1】パラメータ曲面からポリゴンを作る
//   球・円柱・トーラスなどは、2 つの数 (s, t) を 0〜1 で動かすと表面の点が決まる
//   「パラメータ曲面」として書けます。(s, t) を格子状に区切って点を並べ、
//   隣り合う 4 点を 2 枚の三角形でつなげばポリゴンになります (addGrid)。
//   細かく区切るほど丸く、また自由変形でなめらかに曲がります。
//
// 【学習ポイント 2】自由変形 (FFD: Free-Form Deformation)
//   物体を「制御点の格子」で包み、制御点を動かすと中の物体がゴムのように変形する手法
//   (Blender のラティス変形と同じ)。各頂点の格子内での位置 (s,t,u) を 0〜1 で求め、
//       変形後の位置 = Σ B_i(s)·B_j(t)·B_k(u) · 制御点[i][j][k]
//   で計算します。B はベジェ曲線と同じバーンスタイン多項式で、近い制御点ほど強く効きます。
// =====================================================================

/// 生成した形のデータ (ローカル座標)
struct MeshData {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var uvs: [SIMD2<Float>] = []
    var indices: [UInt32] = []

    /// (s, t) ∈ [0,1]² を nu × nv に区切った格子面を追加する。
    /// point(s, t) は (位置, 法線) を返す。三角形の向きは法線と同じ側が表になるようそろえる。
    mutating func addGrid(nu: Int, nv: Int, _ point: (Float, Float) -> (SIMD3<Float>, SIMD3<Float>)) {
        let base = UInt32(positions.count)
        for i in 0...nu {
            for j in 0...nv {
                let s = Float(i) / Float(nu), t = Float(j) / Float(nv)
                let (p, n) = point(s, t)
                positions.append(p)
                normals.append(simd_length(n) > 0 ? simd_normalize(n) : SIMD3(0, 1, 0))
                uvs.append(SIMD2(s, 1 - t))
            }
        }
        let row = UInt32(nv + 1)
        for i in 0..<UInt32(nu) {
            for j in 0..<UInt32(nv) {
                let a = base + i * row + j, b = a + row, c = b + 1, d = a + 1
                addTriangle(a, b, c)
                addTriangle(a, c, d)
            }
        }
    }

    /// 面の向きが頂点法線と逆なら、頂点の順番を入れ替える (glTF は反時計回りが表)
    private mutating func addTriangle(_ a: UInt32, _ b: UInt32, _ c: UInt32) {
        let pa = positions[Int(a)], pb = positions[Int(b)], pc = positions[Int(c)]
        let face = simd_cross(pb - pa, pc - pa)
        let avg = normals[Int(a)] + normals[Int(b)] + normals[Int(c)]
        if simd_dot(face, avg) < 0 { indices += [a, c, b] } else { indices += [a, b, c] }
    }
}

enum PrimitiveKind: String, CaseIterable, Identifiable {
    case cube = "立方体", sphere = "球", cylinder = "円柱", cone = "円錐", torus = "トーラス", plane = "平面"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .cube: return "cube"
        case .sphere: return "circle"
        case .cylinder: return "cylinder"
        case .cone: return "cone"
        case .torus: return "circle.dashed"
        case .plane: return "square"
        }
    }
}

enum GLTFPrimitives {

    /// size = 全体の大きさ, detail = 細かさ (8〜64 程度)
    static func make(_ kind: PrimitiveKind, size: Float, detail: Int) -> MeshData {
        let d = max(4, detail)
        let r = size / 2
        var m = MeshData()
        let tau = Float.pi * 2
        switch kind {
        case .cube:
            // 6 面それぞれを n×n に分割 (自由変形で曲げられるように)
            let n = max(1, d / 2)
            let faces: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
                (SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0)), (SIMD3(-1, 0, 0), SIMD3(0, 0, 1), SIMD3(0, 1, 0)),
                (SIMD3(0, 1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, -1)), (SIMD3(0, -1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, 1)),
                (SIMD3(0, 0, 1), SIMD3(1, 0, 0), SIMD3(0, 1, 0)), (SIMD3(0, 0, -1), SIMD3(-1, 0, 0), SIMD3(0, 1, 0)),
            ]
            for (nrm, u, v) in faces {
                m.addGrid(nu: n, nv: n) { s, t in
                    (nrm * r + u * ((s - 0.5) * size) + v * ((t - 0.5) * size), nrm)
                }
            }
        case .sphere:
            m.addGrid(nu: d * 2, nv: d) { s, t in
                let th = s * tau, ph = t * .pi                  // th: 経度, ph: 北極からの角度
                let n = SIMD3<Float>(sin(ph) * cos(th), cos(ph), sin(ph) * sin(th))
                return (n * r, n)
            }
        case .cylinder:
            let h = size, rr = size / 2
            m.addGrid(nu: d * 2, nv: max(1, d / 2)) { s, t in
                let th = s * tau
                return (SIMD3(rr * cos(th), (t - 0.5) * h, rr * sin(th)), SIMD3(cos(th), 0, sin(th)))
            }
            for sign: Float in [1, -1] {                        // 上下のふた
                m.addGrid(nu: d * 2, nv: max(1, d / 4)) { s, t in
                    let th = s * tau
                    return (SIMD3(t * rr * cos(th), sign * h / 2, t * rr * sin(th)), SIMD3(0, sign, 0))
                }
            }
        case .cone:
            let h = size, rr = size / 2
            m.addGrid(nu: d * 2, nv: max(1, d / 2)) { s, t in
                let th = s * tau
                let p = SIMD3<Float>((1 - t) * rr * cos(th), -h / 2 + t * h, (1 - t) * rr * sin(th))
                return (p, SIMD3(cos(th) * h, rr, sin(th) * h))   // 側面の法線
            }
            m.addGrid(nu: d * 2, nv: max(1, d / 4)) { s, t in
                let th = s * tau
                return (SIMD3(t * rr * cos(th), -h / 2, t * rr * sin(th)), SIMD3(0, -1, 0))
            }
        case .torus:
            let R = size * 0.35, rr = size * 0.15
            m.addGrid(nu: d * 2, nv: d) { s, t in
                let th = s * tau, ph = t * tau
                let n = SIMD3<Float>(cos(ph) * cos(th), sin(ph), cos(ph) * sin(th))
                return (SIMD3(R * cos(th), 0, R * sin(th)) + n * rr, n)
            }
        case .plane:
            m.addGrid(nu: d, nv: d) { s, t in
                (SIMD3((s - 0.5) * size, 0, (t - 0.5) * size), SIMD3(0, 1, 0))
            }
        }
        return m
    }

    /// 三角形の向きから頂点法線を作り直す (変形後に使う)。頂点を共有する面の法線を面積で重み付け平均
    static func smoothNormals(positions p: [SIMD3<Float>], indices: [UInt32]) -> [SIMD3<Float>] {
        var acc = [SIMD3<Float>](repeating: .zero, count: p.count)
        var k = 0
        while k + 2 < indices.count {
            let a = Int(indices[k]), b = Int(indices[k + 1]), c = Int(indices[k + 2])
            k += 3
            guard a < p.count, b < p.count, c < p.count else { continue }
            let f = simd_cross(p[b] - p[a], p[c] - p[a])
            acc[a] += f; acc[b] += f; acc[c] += f
        }
        return acc.map { simd_length($0) > 0 ? simd_normalize($0) : SIMD3(0, 1, 0) }
    }
}

// MARK: - 自由変形 (FFD) の格子
struct FFDLattice {
    /// 各軸の分割数 (制御点は 分割数+1 個ずつ)
    let res: SIMD3<Int>
    /// 格子の範囲 (変形前の箱)
    let lo: SIMD3<Float>
    let hi: SIMD3<Float>
    /// 制御点 (ローカル座標)。番号 = i + (rx+1) * (j + (ry+1) * k)
    var points: [SIMD3<Float>]

    init(lo: SIMD3<Float>, hi: SIMD3<Float>, res: SIMD3<Int>) {
        self.lo = lo; self.hi = hi; self.res = res
        var pts: [SIMD3<Float>] = []
        for k in 0...res.z { for j in 0...res.y { for i in 0...res.x {
            let f = SIMD3<Float>(Float(i) / Float(res.x), Float(j) / Float(res.y), Float(k) / Float(res.z))
            pts.append(lo + (hi - lo) * f)
        }}}
        points = pts
    }

    var restPoints: [SIMD3<Float>] { FFDLattice(lo: lo, hi: hi, res: res).points }

    func index(_ i: Int, _ j: Int, _ k: Int) -> Int { i + (res.x + 1) * (j + (res.y + 1) * k) }

    /// 頂点の格子内の位置 (0〜1)
    func param(of p: SIMD3<Float>) -> SIMD3<Float> {
        let ext = hi - lo
        return SIMD3((p.x - lo.x) / ext.x, (p.y - lo.y) / ext.y, (p.z - lo.z) / ext.z)
    }

    /// バーンスタイン多項式 B(n, i, t) = nCi · t^i · (1-t)^(n-i)
    static func bernstein(_ n: Int, _ i: Int, _ t: Float) -> Float {
        var c: Float = 1
        if i > 0 { for k in 1...i { c = c * Float(n - k + 1) / Float(k) } }
        return c * pow(t, Float(i)) * pow(1 - t, Float(n - i))
    }

    /// 格子内の位置 stu の点が、変形後どこへ行くか
    func deform(_ stu: SIMD3<Float>) -> SIMD3<Float> {
        var bx = [Float](repeating: 0, count: res.x + 1)
        var by = [Float](repeating: 0, count: res.y + 1)
        var bz = [Float](repeating: 0, count: res.z + 1)
        for i in 0...res.x { bx[i] = FFDLattice.bernstein(res.x, i, stu.x) }
        for j in 0...res.y { by[j] = FFDLattice.bernstein(res.y, j, stu.y) }
        for k in 0...res.z { bz[k] = FFDLattice.bernstein(res.z, k, stu.z) }
        var p = SIMD3<Float>(0, 0, 0)
        for k in 0...res.z { for j in 0...res.y {
            let w = by[j] * bz[k]
            for i in 0...res.x { p += points[index(i, j, k)] * (bx[i] * w) }
        }}
        return p
    }

    // ---------- よく使う変形のひな形 (制御点を一括で動かす) ----------
    private var center: SIMD3<Float> { (lo + hi) * 0.5 }

    /// Y 軸まわりにねじる (上へ行くほど回す)。degrees = 上端での回転角
    mutating func twist(degrees: Float) {
        let c = center, h = max(hi.y - lo.y, 1e-6)
        for n in points.indices {
            let p = points[n]
            let a = degrees * .pi / 180 * ((p.y - lo.y) / h - 0.5)
            let x = p.x - c.x, z = p.z - c.z
            points[n] = SIMD3(c.x + x * cos(a) - z * sin(a), p.y, c.z + x * sin(a) + z * cos(a))
        }
    }

    /// 先細り: 上へ行くほど XZ 方向に factor 倍 (下端は 1 倍)
    mutating func taper(factor: Float) {
        let c = center, h = max(hi.y - lo.y, 1e-6)
        for n in points.indices {
            let p = points[n]
            let f = 1 + (factor - 1) * (p.y - lo.y) / h
            points[n] = SIMD3(c.x + (p.x - c.x) * f, p.y, c.z + (p.z - c.z) * f)
        }
    }

    /// 曲げ: X 方向の位置に応じて上下に反らせる (端が amount × 高さ だけ上がる)
    mutating func bend(amount: Float) {
        let c = center, w = max(hi.x - lo.x, 1e-6), h = max(hi.y - lo.y, 1e-6)
        for n in points.indices {
            let p = points[n]
            let s = (p.x - c.x) / (w / 2)                         // -1〜1
            points[n] = SIMD3(p.x, p.y + amount * h * s * s, p.z)
        }
    }

    /// 膨らませる: 中央ほど外へ押し出す
    mutating func bulge(amount: Float) {
        let c = center, h = max(hi.y - lo.y, 1e-6)
        for n in points.indices {
            let p = points[n]
            let t = (p.y - lo.y) / h
            let f = 1 + amount * 4 * t * (1 - t)
            points[n] = SIMD3(c.x + (p.x - c.x) * f, p.y, c.z + (p.z - c.z) * f)
        }
    }
}
