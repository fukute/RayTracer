import Foundation
import simd

// =====================================================================
// SceneBaker.swift  — シーンのすべての物体を「三角形」に変換する (GPU / SceneKit 用)
// ---------------------------------------------------------------------
// 【なぜ三角形にするのか】
//   CPU 版レンダラは、球・トーラス・SDF・ボクセルなどを「数式」のまま光線と交差させます。
//   GPU (Metal) や SceneKit は三角形を扱うのが最も得意なので、どの形も三角形の集まりに
//   置き換えてから渡します。こうすると GPU 側のプログラムは「三角形 1 種類」だけ扱えばよく、
//   シーンのすべての形を同じ仕組みで高速に描けます。
//
//   ・球・円柱・円錐・トーラス … パラメータ曲面を格子に区切る (GLTFPrimitives の addGrid)
//   ・SDF・穴あき立方体       … マーチングテトラヘドラ法 (下で解説) で表面を取り出す
//   ・ボクセル               … 中身のあるマスの「外に面した面」だけを四角形にする
//   ・メッシュ / glTF        … 読み込み済みの三角形をそのまま使う
//   ・無限平面               … 十分に大きな四角形
// =====================================================================

/// 1 つの物体を三角形にしたもの (物体のローカル座標)
struct BakedMesh {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var uvs: [SIMD2<Float>] = []
    var indices: [UInt32] = []
    var triMaterial: [UInt16] = []     // materials の番号 (三角形ごと)
    var materials: [Material] = []

    var triangleCount: Int { indices.count / 3 }

    /// MeshData (位置・法線・UV・インデックス) を、材質番号 mat で追加する
    mutating func append(_ m: MeshData, material mat: Int, transform: simd_float4x4? = nil) {
        let base = UInt32(positions.count)
        if let t = transform {
            let n3 = simd_float3x3(SIMD3(t.columns.0.x, t.columns.0.y, t.columns.0.z),
                                   SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z),
                                   SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)).inverse.transpose
            for p in m.positions { let q = t * SIMD4(p.x, p.y, p.z, 1); positions.append(SIMD3(q.x, q.y, q.z)) }
            for n in m.normals { let q = n3 * n; normals.append(simd_length(q) > 0 ? simd_normalize(q) : n) }
        } else {
            positions += m.positions
            normals += m.normals
        }
        uvs += m.uvs.count == m.positions.count ? m.uvs : [SIMD2<Float>](repeating: .zero, count: m.positions.count)
        indices += m.indices.map { $0 + base }
        triMaterial += [UInt16](repeating: UInt16(mat), count: m.indices.count / 3)
    }
}

/// シーン全体をワールド座標の三角形にしたもの
struct BakedWorld {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var uvs: [SIMD2<Float>] = []
    var indices: [UInt32] = []
    var triMaterial: [UInt16] = []
    var materials: [Material] = []
    var triangleCount: Int { indices.count / 3 }
}

// MARK: - 形ごとのポリゴン生成
enum Tessellator {
    static let tau = Float.pi * 2

    static func sphere(r: Float, detail d: Int) -> MeshData {
        var m = MeshData()
        m.addGrid(nu: d * 2, nv: d) { s, t in
            let th = s * tau, ph = t * .pi
            let n = SIMD3<Float>(sin(ph) * cos(th), cos(ph), sin(ph) * sin(th))
            return (n * r, n)
        }
        return m
    }

    /// 中心原点・半サイズ h の箱 (6 面)
    static func box(half h: SIMD3<Float>) -> MeshData {
        var m = MeshData()
        for a in 0..<3 {
            for s: Float in [1, -1] {
                var n = SIMD3<Float>(0, 0, 0); n[a] = s
                var u = SIMD3<Float>(0, 0, 0); u[(a + 1) % 3] = 1
                var v = SIMD3<Float>(0, 0, 0); v[(a + 2) % 3] = 1
                let hu = h[(a + 1) % 3], hv = h[(a + 2) % 3], hn = h[a]
                m.addGrid(nu: 1, nv: 1) { x, y in
                    (n * hn + u * ((x - 0.5) * 2 * hu) + v * ((y - 0.5) * 2 * hv), n)
                }
            }
        }
        return m
    }

    /// y = -h/2 〜 h/2 の円柱 (CPU 版の Cylinder と同じ置き方)
    static func cylinder(r: Float, h: Float, detail d: Int) -> MeshData {
        var m = MeshData()
        m.addGrid(nu: d * 2, nv: 1) { s, t in
            let th = s * tau
            return (SIMD3(r * cos(th), (t - 0.5) * h, r * sin(th)), SIMD3(cos(th), 0, sin(th)))
        }
        for sign: Float in [1, -1] {
            m.addGrid(nu: d * 2, nv: 1) { s, t in
                let th = s * tau
                return (SIMD3(t * r * cos(th), sign * h / 2, t * r * sin(th)), SIMD3(0, sign, 0))
            }
        }
        return m
    }

    /// 底面 y = -h/2、頂点 y = +h/2 の円錐
    static func cone(r: Float, h: Float, detail d: Int) -> MeshData {
        var m = MeshData()
        m.addGrid(nu: d * 2, nv: max(1, d / 4)) { s, t in
            let th = s * tau
            return (SIMD3((1 - t) * r * cos(th), -h / 2 + t * h, (1 - t) * r * sin(th)),
                    SIMD3(cos(th) * h, r, sin(th) * h))
        }
        m.addGrid(nu: d * 2, nv: 1) { s, t in
            let th = s * tau
            return (SIMD3(t * r * cos(th), -h / 2, t * r * sin(th)), SIMD3(0, -1, 0))
        }
        return m
    }

    static func torus(R: Float, r: Float, detail d: Int) -> MeshData {
        var m = MeshData()
        m.addGrid(nu: d * 2, nv: d) { s, t in
            let th = s * tau, ph = t * tau
            let n = SIMD3<Float>(cos(ph) * cos(th), sin(ph), cos(ph) * sin(th))
            return (SIMD3(R * cos(th), 0, R * sin(th)) + n * r, n)
        }
        return m
    }

    /// 点 c を中心、法線 n の大きな正方形 (無限平面の代わり)
    static func quad(center c: SIMD3<Float>, normal nIn: SIMD3<Float>, size: Float) -> MeshData {
        let n = simd_normalize(nIn)
        var u = simd_cross(abs(n.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0), n)
        u = simd_normalize(u)
        let v = simd_cross(n, u)
        var m = MeshData()
        m.addGrid(nu: 1, nv: 1) { s, t in
            (c + u * ((s - 0.5) * size) + v * ((t - 0.5) * size), n)
        }
        return m
    }

    /// シェルピンスキーのピラミッド (ShapeBuilder.sierpinski と同じ形)
    static func sierpinski(edge: Double, levels: Int) -> MeshData {
        var m = MeshData()
        func f3(_ v: Vec3) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }
        func tri(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ center: SIMD3<Float>) {
            var n = simd_cross(b - a, c - a)
            guard simd_length(n) > 0 else { return }
            n = simd_normalize(n)
            var bb = b, cc = c
            if simd_dot(n, (a + b + c) / 3 - center) < 0 { n = -n; swap(&bb, &cc) }   // 外向きにそろえる
            let base = UInt32(m.positions.count)
            m.positions += [a, bb, cc]; m.normals += [n, n, n]; m.uvs += [.zero, .zero, .zero]
            m.indices += [base, base + 1, base + 2]
        }
        func recurse(_ v: [SIMD3<Float>], _ level: Int) {
            if level == 0 {
                let c = (v[0] + v[1] + v[2] + v[3]) / 4
                for f in [[0, 1, 2], [0, 1, 3], [1, 2, 3], [0, 2, 3]] { tri(v[f[0]], v[f[1]], v[f[2]], c) }
                return
            }
            for i in 0..<4 {
                var sub: [SIMD3<Float>] = []
                for j in 0..<4 { sub.append(i == j ? v[i] : (v[i] + v[j]) / 2) }
                recurse(sub, level - 1)
            }
        }
        recurse(ShapeBuilder.tetraVertices(edge: edge).map { f3($0) }, max(0, min(levels, 5)))
        return m
    }

    /// ボクセル: 中身のあるマスの、空のマス (または外) に面した面だけを四角形にする。
    /// 戻り値の材質番号は VoxelGrid.materials の番号
    static func voxel(_ g: VoxelGrid) -> (MeshData, [UInt16]) {
        var m = MeshData()
        var mats: [UInt16] = []
        func filled(_ x: Int, _ y: Int, _ z: Int) -> Int16 {
            guard x >= 0, y >= 0, z >= 0, x < g.nx, y < g.ny, z < g.nz else { return -1 }
            return g.cells[(y * g.nz + z) * g.nx + x]
        }
        let cs = Float(g.cell)
        let o = SIMD3<Float>(Float(g.origin.x), Float(g.origin.y), Float(g.origin.z))
        let dirs: [SIMD3<Int>] = [SIMD3(1, 0, 0), SIMD3(-1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, -1, 0), SIMD3(0, 0, 1), SIMD3(0, 0, -1)]
        for y in 0..<g.ny { for z in 0..<g.nz { for x in 0..<g.nx {
            let c = filled(x, y, z)
            guard c >= 0 else { continue }
            let center = o + (SIMD3<Float>(Float(x), Float(y), Float(z)) + 0.5) * cs
            for d in dirs where filled(x + d.x, y + d.y, z + d.z) < 0 {
                let n = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                let before = m.indices.count
                m.append(Tessellator.quad(center: center + n * (cs / 2), normal: n, size: cs))
                mats += [UInt16](repeating: UInt16(max(0, Int(c))), count: (m.indices.count - before) / 3)
            }
        }}}
        return (m, mats)
    }

    // MARK: マーチングテトラヘドラ法
    // 【学習ポイント】SDF の表面 (f = 0) をポリゴンにする方法
    //   空間を小さな立方体に区切り、各立方体をさらに 6 個の四面体に分けます。
    //   四面体の 4 頂点で f の符号 (内側 < 0) を調べ、
    //     内側の頂点が 1 個 or 3 個 → 三角形 1 枚
    //     内側の頂点が 2 個       → 四角形 (三角形 2 枚)
    //   を、符号が変わる辺の上 (f = 0 になる位置を直線で補間) に置きます。
    //   マーチングキューブ法より表が小さく (場合分けが 3 通り)、穴も開きません。
    static func polygonize(lo: SIMD3<Float>, hi: SIMD3<Float>, res: Int, _ f: (SIMD3<Float>) -> Float) -> MeshData {
        let n = max(4, res)
        let step = (hi - lo) / Float(n)
        let np = n + 1
        var vals = [Float](repeating: 0, count: np * np * np)
        // 格子点の値を先に全部計算 (z の層ごとに全コアで並列)
        vals.withUnsafeMutableBufferPointer { buf in
            DispatchQueue.concurrentPerform(iterations: np) { k in
                for j in 0..<np { for i in 0..<np {
                    buf[(k * np + j) * np + i] = f(lo + SIMD3(Float(i), Float(j), Float(k)) * step)
                }}
            }
        }
        func grad(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let e = simd_reduce_min(step) * 0.5
            let g = SIMD3<Float>(f(p + SIMD3(e, 0, 0)) - f(p - SIMD3(e, 0, 0)),
                                 f(p + SIMD3(0, e, 0)) - f(p - SIMD3(0, e, 0)),
                                 f(p + SIMD3(0, 0, e)) - f(p - SIMD3(0, 0, e)))
            return simd_length(g) > 0 ? simd_normalize(g) : SIMD3(0, 1, 0)
        }
        var m = MeshData()
        func emit(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) {
            let na = grad(a), nb = grad(b), nc = grad(c)
            let face = simd_cross(b - a, c - a)
            if simd_length(face) < 1e-12 { return }
            let base = UInt32(m.positions.count)
            if simd_dot(face, na + nb + nc) < 0 {                 // 外向き (f が増える向き) に裏返す
                m.positions += [a, c, b]; m.normals += [na, nc, nb]
            } else {
                m.positions += [a, b, c]; m.normals += [na, nb, nc]
            }
            m.uvs += [.zero, .zero, .zero]
            m.indices += [base, base + 1, base + 2]
        }
        let corner: [SIMD3<Int>] = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0),
                                    SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(1, 1, 1), SIMD3(0, 1, 1)]
        let tets: [[Int]] = [[0, 5, 1, 6], [0, 1, 2, 6], [0, 2, 3, 6], [0, 3, 7, 6], [0, 7, 4, 6], [0, 4, 5, 6]]
        var p = [SIMD3<Float>](repeating: .zero, count: 8)
        var v = [Float](repeating: 0, count: 8)
        for k in 0..<n { for j in 0..<n { for i in 0..<n {
            var anyIn = false, anyOut = false
            for c in 0..<8 {
                let ci = i + corner[c].x, cj = j + corner[c].y, ck = k + corner[c].z
                v[c] = vals[(ck * np + cj) * np + ci]
                p[c] = lo + SIMD3(Float(ci), Float(cj), Float(ck)) * step
                if v[c] < 0 { anyIn = true } else { anyOut = true }
            }
            guard anyIn && anyOut else { continue }                // 表面を含まない立方体は飛ばす
            for t in tets {
                let tv = [v[t[0]], v[t[1]], v[t[2]], v[t[3]]]
                let tp = [p[t[0]], p[t[1]], p[t[2]], p[t[3]]]
                let inside = (0..<4).filter { tv[$0] < 0 }
                let outside = (0..<4).filter { tv[$0] >= 0 }
                func edge(_ a: Int, _ b: Int) -> SIMD3<Float> {
                    let d = tv[a] - tv[b]
                    let s = abs(d) < 1e-12 ? 0.5 : tv[a] / d
                    return tp[a] + (tp[b] - tp[a]) * min(max(s, 0), 1)
                }
                switch inside.count {
                case 1:
                    let a = inside[0]
                    emit(edge(a, outside[0]), edge(a, outside[1]), edge(a, outside[2]))
                case 3:
                    let a = outside[0]
                    emit(edge(a, inside[0]), edge(a, inside[1]), edge(a, inside[2]))
                case 2:
                    let a = inside[0], b = inside[1], c = outside[0], d = outside[1]
                    let q0 = edge(a, c), q1 = edge(a, d), q2 = edge(b, d), q3 = edge(b, c)
                    emit(q0, q1, q2); emit(q0, q2, q3)
                default:
                    break
                }
            }
        }}}
        return m
    }
}

extension MeshData {
    /// 別の MeshData を後ろにつなげる
    mutating func append(_ o: MeshData) {
        let base = UInt32(positions.count)
        positions += o.positions; normals += o.normals
        uvs += o.uvs.count == o.positions.count ? o.uvs : [SIMD2<Float>](repeating: .zero, count: o.positions.count)
        indices += o.indices.map { $0 + base }
    }

    /// TriangleMesh (CPU レンダラ用) に変換
    func makeTriangleMesh(material: Material) -> TriangleMesh {
        TriangleMesh(positions: positions, normals: normals, uvs: uvs, tangents: [], indices: indices,
                     triangleMaterials: [], materials: [material])
    }
}

// MARK: - シーン全体の変換
final class SceneBaker {
    let loader: SceneLoader
    /// 曲面の分割の細かさ / SDF の格子の細かさ
    var detail = 48
    var sdfResolution = 96
    private var cache: [Int: BakedMesh] = [:]
    private let lock = NSLock()

    init(loader: SceneLoader) { self.loader = loader }

    private func f3(_ v: Vec3) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }

    /// 物体 i をローカル座標の三角形にする (結果は覚えておき、アニメーションの全フレームで使い回す)
    func localMesh(_ i: Int) -> BakedMesh? { localMesh(i, time: 0) }

    /// glTF のアニメーションで形が変わる物体は、時刻 time のポーズで作る (これは覚えない)
    func localMesh(_ i: Int, time: Double) -> BakedMesh? {
        if time != 0, loader.isTimeVarying(i) {
            guard let tm = loader.shape(i, at: time) as? TriangleMesh else { return nil }
            return SceneBaker.baked(tm)
        }
        lock.lock(); defer { lock.unlock() }
        if let c = cache[i] { return c }
        let objs = loader.sceneFile.objects
        guard objs.indices.contains(i) else { return nil }
        let o = objs[i]
        let mat: Material = loader.material(named: o.material) ?? DiffuseMaterial(color: Vec3(0.7, 0.7, 0.7))
        var b = BakedMesh()
        b.materials = [mat]
        let r = Float(o.radius ?? 1), h = Float(o.height ?? 2)
        switch o.type {
        case "sphere":
            b.append(Tessellator.sphere(r: r, detail: detail), material: 0)
        case "box":
            let s = o.size ?? [2, 2, 2]
            b.append(Tessellator.box(half: SIMD3(Float(s[0]), Float(s[1]), Float(s[2])) / 2), material: 0)
        case "cylinder":
            b.append(Tessellator.cylinder(r: r, h: h, detail: detail), material: 0)
        case "cone":
            b.append(Tessellator.cone(r: r, h: h, detail: detail), material: 0)
        case "torus":
            b.append(Tessellator.torus(R: r, r: Float(o.innerRadius ?? 0.3), detail: detail), material: 0)
        case "sierpinski":
            b.append(Tessellator.sierpinski(edge: o.radius ?? 2, levels: o.levels ?? 3), material: 0)
        case "cubeframe":
            // ShapeBuilder.cubeFrame と同じ: 12 本の棒 + 8 個の角の球
            let hs = Float((o.size?.first ?? 2) / 2), bar = Float(o.innerRadius ?? 0.12)
            for sx: Float in [-1, 1] { for sy: Float in [-1, 1] { for sz: Float in [-1, 1] {
                var t = matrix_identity_float4x4; t.columns.3 = SIMD4(sx * hs, sy * hs, sz * hs, 1)
                b.append(Tessellator.sphere(r: bar * 1.3, detail: 8), material: 0, transform: t)
            }}}
            for s1: Float in [-1, 1] { for s2: Float in [-1, 1] {
                let bars: [(SIMD3<Float>, SIMD3<Float>)] = [
                    (SIMD3(0, s1 * hs, s2 * hs), SIMD3(hs, bar, bar)),
                    (SIMD3(s1 * hs, 0, s2 * hs), SIMD3(bar, hs, bar)),
                    (SIMD3(s1 * hs, s2 * hs, 0), SIMD3(bar, bar, hs)),
                ]
                for (c, half) in bars {
                    var t = matrix_identity_float4x4; t.columns.3 = SIMD4(c.x, c.y, c.z, 1)
                    b.append(Tessellator.box(half: half), material: 0, transform: t)
                }
            }}
        case "gear":
            // ShapeBuilder.gear と同じ: トーラス + 外周の歯
            let R = Float(o.radius ?? 0.6), tube = Float(o.innerRadius ?? 0.25)
            b.append(Tessellator.torus(R: R, r: tube, detail: detail), material: 0)
            let n = max(6, o.levels ?? 36)
            let rim = R + tube * 0.85
            let width = 2 * Float.pi * rim / Float(n) * 0.45
            for k in 0..<n {
                let a = 2 * Double.pi * Double(k) / Double(n)
                let tr = Transform(position: Vec3(cos(a) * Double(rim), 0, sin(a) * Double(rim)),
                                   rotation: Vec3(0, -a * 180 / .pi, 0), scale: Vec3(1, 1, 1))
                b.append(Tessellator.box(half: SIMD3(tube * 0.30, tube * 0.95, width / 2)), material: 0,
                         transform: SceneBaker.floatMatrix(tr.matrix))
            }
        case "holedcube":
            guard let hc = loader.cachedShape(i) as? HoledCube else { return nil }
            let half = Float(hc.half), bigR = Float(hc.bigR), holeR = Float(hc.holeR)
            let holes = hc.holes.map { f3($0) }
            let d = half * 1.02
            b.append(Tessellator.polygonize(lo: SIMD3(repeating: -d), hi: SIMD3(repeating: d), res: sdfResolution) { p in
                // 立方体 ∩ 大きな球 − 穴の球  (= max(箱, 球, −穴) の距離関数)
                let q = simd_abs(p) - SIMD3(repeating: half)
                var dist = simd_length(simd_max(q, SIMD3(repeating: 0))) + min(max(q.x, max(q.y, q.z)), 0)
                dist = max(dist, simd_length(p) - bigR)
                for c in holes { dist = max(dist, holeR - simd_length(p - c)) }
                return dist
            }, material: 0)
        case "sdf":
            guard let sdf = loader.cachedShape(i) as? SDFObject else { return nil }
            let hv = f3(sdf.half)
            let fn = sdf.f
            b.append(Tessellator.polygonize(lo: -hv, hi: hv, res: sdfResolution) { p in
                Float(fn(Vec3(Double(p.x), Double(p.y), Double(p.z))))
            }, material: 0)
        case "voxel":
            guard let g = loader.cachedShape(i) as? VoxelGrid else { return nil }
            let (m, mats) = Tessellator.voxel(g)
            b.materials = g.materials
            b.append(m, material: 0)
            b.triMaterial = mats
        case "mesh":
            guard let tm = loader.cachedShape(i) as? TriangleMesh else { return nil }
            b = SceneBaker.baked(tm)
        default:
            print(loc("ℹ️ GPU: 形 \(o.type) は三角形にできないため省略します"))
            return nil
        }
        cache[i] = b
        return b
    }

    static func baked(_ tm: TriangleMesh) -> BakedMesh {
        var b = BakedMesh()
        b.positions = tm.pos
        b.normals = tm.nrm.count == tm.pos.count ? tm.nrm : GLTFPrimitives.smoothNormals(positions: tm.pos, indices: tm.idx)
        b.uvs = tm.uv.count == tm.pos.count ? tm.uv : [SIMD2<Float>](repeating: .zero, count: tm.pos.count)
        b.indices = tm.idx
        b.triMaterial = tm.triMat
        b.materials = tm.materials
        return b
    }

    static func floatMatrix(_ m: simd_double4x4) -> simd_float4x4 {
        func c(_ v: SIMD4<Double>) -> SIMD4<Float> { SIMD4<Float>(Float(v.x), Float(v.y), Float(v.z), Float(v.w)) }
        return simd_float4x4(c(m.columns.0), c(m.columns.1), c(m.columns.2), c(m.columns.3))
    }

    /// 無限平面の代わりの四角形 (ワールド座標)。大きさはシーンの規模に合わせる
    func planeMesh(_ o: ObjectConfig, at time: Double, extent: Float) -> MeshData {
        let n = o.normal.map { SIMD3<Float>(Float($0[0]), Float($0[1]), Float($0[2])) } ?? SIMD3(0, 1, 0)
        let p = f3(AnimEval.transform(of: o, at: time).position)
        return Tessellator.quad(center: p, normal: n, size: extent)
    }

    /// 時刻 time のシーン全体をワールド座標の三角形にする
    func bake(at time: Double) -> BakedWorld {
        var w = BakedWorld()
        var matIndex: [ObjectIdentifier: Int] = [:]
        func globalMaterial(_ m: Material) -> UInt16 {
            let id = ObjectIdentifier(m)
            if let k = matIndex[id] { return UInt16(k) }
            w.materials.append(m)
            matIndex[id] = w.materials.count - 1
            return UInt16(w.materials.count - 1)
        }
        let objs = loader.sceneFile.objects
        var planes: [Int] = []
        // 1) 先に通常の物体 (平面以外) をローカル → ワールドへ
        for (i, o) in objs.enumerated() where o.visible != false {
            if o.type == "plane" { planes.append(i); continue }
            guard let m = localMesh(i, time: time) else { continue }
            let t = SceneBaker.floatMatrix(AnimEval.transform(of: o, at: time).matrix)
            let n3 = simd_float3x3(SIMD3(t.columns.0.x, t.columns.0.y, t.columns.0.z),
                                   SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z),
                                   SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)).inverse.transpose
            let flip = simd_determinant(n3) < 0                  // 裏返しの拡大なら三角形の向きを反転
            let base = UInt32(w.positions.count)
            w.positions.reserveCapacity(w.positions.count + m.positions.count)
            for p in m.positions { let q = t * SIMD4(p.x, p.y, p.z, 1); w.positions.append(SIMD3(q.x, q.y, q.z)) }
            for nn in m.normals { let q = n3 * nn; w.normals.append(simd_length(q) > 0 ? simd_normalize(q) : nn) }
            w.uvs += m.uvs
            if flip {
                var k = 0
                while k + 2 < m.indices.count {
                    w.indices += [m.indices[k] + base, m.indices[k + 2] + base, m.indices[k + 1] + base]; k += 3
                }
            } else {
                w.indices += m.indices.map { $0 + base }
            }
            let lut = m.materials.map { globalMaterial($0) }
            w.triMaterial += m.triMaterial.map { lut.indices.contains(Int($0)) ? lut[Int($0)] : (lut.first ?? 0) }
        }
        // 2) 平面は、物体全体の大きさの 200 倍の四角形にする (地平線まで続いて見えるように)
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for p in w.positions { lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p) }
        let size = w.positions.isEmpty ? 10 : max(simd_length(hi - lo), 1)
        for i in planes {
            let o = objs[i]
            let mat: Material = loader.material(named: o.material) ?? DiffuseMaterial(color: Vec3(0.7, 0.7, 0.7))
            let q = planeMesh(o, at: time, extent: size * 200)
            let base = UInt32(w.positions.count)
            w.positions += q.positions; w.normals += q.normals; w.uvs += q.uvs
            w.indices += q.indices.map { $0 + base }
            let g = globalMaterial(mat)
            w.triMaterial += [UInt16](repeating: g, count: q.indices.count / 3)
        }
        return w
    }
}
