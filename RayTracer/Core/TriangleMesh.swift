import Foundation
import simd

// =====================================================================
// TriangleMesh.swift  — 大量の三角形を高速・省メモリに扱うメッシュ
// ---------------------------------------------------------------------
// 【学習ポイント】
//   数十万〜百万枚の三角形 (車の 3D モデルなど) を、1枚ずつ別のオブジェクトに
//   すると、メモリも時間も大きく消費します。そこでこのクラスでは
//     ・頂点の位置/法線/UV を Float の「配列」にまとめて持つ (省メモリ)
//     ・三角形は「頂点番号 3 つ」で表す (インデックス方式)
//     ・BVH (境界箱の木) も「配列」に平らに並べる (キャッシュ効率が良い)
//   という、ゲームエンジンや本格的なレンダラと同じ作りにしています。
//
//   BVH の作り方は SAH (Surface Area Heuristic):
//     「箱の表面積 ≒ レイが当たる確率」と考え、
//       コスト = 左の三角形数 × 左の箱の表面積 + 右の三角形数 × 右の箱の表面積
//     が最小になる位置で三角形を左右に分ける。重心を 12 個の区間 (ビン) に
//     振り分けて候補を絞る「ビン分割 SAH」なので、構築も速い。
//
//   たどり方は「近い子から先に」調べ、遠い子はスタックに積んでおく。
//   近い子で当たれば、遠い子の箱はより遠いので調べずに済むことが多い。
// =====================================================================

/// 材質が「面の細部」を提供するためのプロトコル (glTF 材質が実装する)
protocol SurfaceDetail: AnyObject {
    /// 透明度による切り抜きを使うか (葉っぱや窓など)
    var hasCutout: Bool { get }
    /// この UV の点を「無いもの」として扱うなら true
    func isCutout(u: Double, v: Double) -> Bool
    /// 法線マップを持つか
    var hasNormalMap: Bool { get }
    /// 接空間の法線 (x: 接線方向, y: 従接線方向, z: 面の法線方向)
    func tangentNormal(u: Double, v: Double) -> Vec3?
}

/// 配列に平らに並べる BVH ノード (32 バイト)
struct FlatBVHNode {
    var bmin: SIMD3<Float>
    var bmax: SIMD3<Float>
    /// 葉: 最初の三角形番号 / 内部ノード: 右の子のノード番号 (左の子は自分の次)
    var start: Int32
    /// 葉: 三角形の数 / 内部ノード: 0
    var count: Int32
}

final class TriangleMesh: Hittable {
    let pos: [SIMD3<Float>]
    let nrm: [SIMD3<Float>]       // 空なら面の向きをそのまま使う
    let uv: [SIMD2<Float>]        // 空なら UV = 0
    let tan: [SIMD4<Float>]       // 空 (または長さ0) なら UV から計算
    let idx: [UInt32]             // 三角形 k の頂点 = idx[3k], idx[3k+1], idx[3k+2]
    let triMat: [UInt16]          // 三角形ごとの材質番号
    let materials: [Material]
    private let details: [SurfaceDetail?]
    private let nodes: [FlatBVHNode]

    var triangleCount: Int { idx.count / 3 }

    init(positions: [SIMD3<Float>], normals: [SIMD3<Float>], uvs: [SIMD2<Float>], tangents: [SIMD4<Float>],
         indices: [UInt32], triangleMaterials: [UInt16], materials: [Material]) {
        pos = positions
        nrm = normals.count == positions.count ? normals : []
        uv = uvs.count == positions.count ? uvs : []
        tan = tangents.count == positions.count ? tangents : []
        self.materials = materials
        details = materials.map { $0 as? SurfaceDetail }

        // BVH を作り、葉の三角形が配列上で連続するよう並べ替える
        let triCount = indices.count / 3
        let mats = triangleMaterials.count == triCount ? triangleMaterials : [UInt16](repeating: 0, count: triCount)
        let (builtNodes, order) = TriangleMesh.buildBVH(positions: positions, indices: indices)
        var newIdx = [UInt32](repeating: 0, count: triCount * 3)
        var newMat = [UInt16](repeating: 0, count: triCount)
        for (k, t) in order.enumerated() {
            let s = Int(t)
            newIdx[3 * k] = indices[3 * s]
            newIdx[3 * k + 1] = indices[3 * s + 1]
            newIdx[3 * k + 2] = indices[3 * s + 2]
            newMat[k] = mats[s]
        }
        idx = newIdx
        triMat = newMat
        nodes = builtNodes
    }

    // MARK: - BVH 構築 (ビン分割 SAH)
    static func buildBVH(positions P: [SIMD3<Float>], indices I: [UInt32]) -> ([FlatBVHNode], [Int32]) {
        let n = I.count / 3
        if n == 0 { return ([], []) }
        // 三角形ごとの箱と重心を先に計算しておく
        var tmin = [SIMD3<Float>](repeating: .zero, count: n)
        var tmax = [SIMD3<Float>](repeating: .zero, count: n)
        var cen = [SIMD3<Float>](repeating: .zero, count: n)
        for t in 0..<n {
            let a = P[Int(I[3 * t])], b = P[Int(I[3 * t + 1])], c = P[Int(I[3 * t + 2])]
            tmin[t] = pointwiseMin(a, pointwiseMin(b, c))
            tmax[t] = pointwiseMax(a, pointwiseMax(b, c))
            cen[t] = (tmin[t] + tmax[t]) * 0.5
        }
        var order = (0..<n).map { Int32($0) }
        var nodes: [FlatBVHNode] = []
        nodes.reserveCapacity(2 * n / 3 + 1)

        func area(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>) -> Float {
            let e = pointwiseMax(hi - lo, SIMD3<Float>(repeating: 0))
            return e.x * e.y + e.y * e.z + e.z * e.x
        }

        let bins = 12
        let inf = SIMD3<Float>(repeating: .infinity)

        // [lo, hi) の三角形でノードを作り、そのノード番号を返す
        func build(_ lo: Int, _ hi: Int, _ depth: Int) -> Int {
            let me = nodes.count
            var bmin = inf, bmax = -inf, cmin = inf, cmax = -inf
            for i in lo..<hi {
                let t = Int(order[i])
                bmin = pointwiseMin(bmin, tmin[t]); bmax = pointwiseMax(bmax, tmax[t])
                cmin = pointwiseMin(cmin, cen[t]);  cmax = pointwiseMax(cmax, cen[t])
            }
            nodes.append(FlatBVHNode(bmin: bmin, bmax: bmax, start: Int32(lo), count: Int32(hi - lo)))
            let count = hi - lo
            if count <= 4 { return me }                              // 少なければ葉

            let ext = cmax - cmin
            var axis = 0
            if ext.y > ext[axis] { axis = 1 }
            if ext.z > ext[axis] { axis = 2 }
            var mid = lo + count / 2                                  // 既定は個数で半分 (保険)

            if ext[axis] > 1e-9 && depth < 48 {
                // 重心をビンに振り分ける
                var cnt = [Int](repeating: 0, count: bins)
                var bbmin = [SIMD3<Float>](repeating: inf, count: bins)
                var bbmax = [SIMD3<Float>](repeating: -inf, count: bins)
                let scale = Float(bins) / ext[axis] * 0.9999
                let c0 = cmin[axis]
                for i in lo..<hi {
                    let t = Int(order[i])
                    let b = Swift.min(bins - 1, Swift.max(0, Int((cen[t][axis] - c0) * scale)))
                    cnt[b] += 1
                    bbmin[b] = pointwiseMin(bbmin[b], tmin[t]); bbmax[b] = pointwiseMax(bbmax[b], tmax[t])
                }
                // 右側から累積 (各分割位置の右側の個数と表面積)
                var rCnt = [Int](repeating: 0, count: bins)
                var rArea = [Float](repeating: 0, count: bins)
                var accMin = inf, accMax = -inf, acc = 0
                for b in stride(from: bins - 1, to: 0, by: -1) {
                    acc += cnt[b]
                    if cnt[b] > 0 { accMin = pointwiseMin(accMin, bbmin[b]); accMax = pointwiseMax(accMax, bbmax[b]) }
                    rCnt[b] = acc
                    rArea[b] = acc > 0 ? area(accMin, accMax) : 0
                }
                // 左側から累積しつつ、コスト最小の分割位置を探す
                var bestCost = Float.infinity, best = -1
                accMin = inf; accMax = -inf; acc = 0
                for b in 0..<(bins - 1) {
                    acc += cnt[b]
                    if cnt[b] > 0 { accMin = pointwiseMin(accMin, bbmin[b]); accMax = pointwiseMax(accMax, bbmax[b]) }
                    if acc == 0 || rCnt[b + 1] == 0 { continue }
                    let cost = Float(acc) * area(accMin, accMax) + Float(rCnt[b + 1]) * rArea[b + 1]
                    if cost < bestCost { bestCost = cost; best = b }
                }
                if best >= 0 {
                    // 分けないほうが安いなら葉にする
                    if count <= 8 && bestCost >= Float(count) * area(bmin, bmax) { return me }
                    // ビン番号 <= best を左、それ以外を右へ (その場で並べ替え)
                    var i = lo, j = hi - 1
                    while i <= j {
                        let t = Int(order[i])
                        let b = Swift.min(bins - 1, Swift.max(0, Int((cen[t][axis] - c0) * scale)))
                        if b <= best { i += 1 } else { order.swapAt(i, j); j -= 1 }
                    }
                    if i > lo && i < hi { mid = i }
                }
            } else if count <= 16 {
                return me                                             // 重心が全部同じ点 → 葉
            }

            _ = build(lo, mid, depth + 1)                             // 左の子 = me + 1
            let right = build(mid, hi, depth + 1)
            nodes[me].start = Int32(right)
            nodes[me].count = 0
            return me
        }
        _ = build(0, n, 0)
        return (nodes, order)
    }

    // MARK: - 交差判定

    @inline(__always) private func f3(_ v: Vec3) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }
    @inline(__always) private func d3(_ v: SIMD3<Float>) -> Vec3 { Vec3(Double(v.x), Double(v.y), Double(v.z)) }
    @inline(__always) private func d2(_ v: SIMD2<Float>) -> SIMD2<Double> { SIMD2<Double>(Double(v.x), Double(v.y)) }
    @inline(__always) private func d4(_ v: SIMD4<Float>) -> SIMD4<Double> {
        SIMD4<Double>(Double(v.x), Double(v.y), Double(v.z), Double(v.w))
    }

    /// レイと箱の交差。当たれば入る距離、外れれば +∞
    @inline(__always)
    private func boxEnter(_ n: FlatBVHNode, _ o: SIMD3<Float>, _ inv: SIMD3<Float>, _ tmin: Float, _ tmax: Float) -> Float {
        let t1 = (n.bmin - o) * inv
        let t2 = (n.bmax - o) * inv
        let lo = Swift.max(pointwiseMin(t1, t2).max(), tmin)
        let hi = Swift.min(pointwiseMax(t1, t2).min(), tmax)
        return hi >= lo ? lo : Float.infinity
    }

    /// 三角形 k とレイの交差 (Möller–Trumbore)。当たれば (t, u, v)
    @inline(__always)
    private func intersect(_ k: Int, _ ro: Vec3, _ rd: Vec3, _ tMin: Double, _ tMax: Double) -> (Double, Double, Double)? {
        let a = d3(pos[Int(idx[3 * k])]), b = d3(pos[Int(idx[3 * k + 1])]), c = d3(pos[Int(idx[3 * k + 2])])
        let e1 = b - a, e2 = c - a
        let p = rd.cross(e2)
        let det = e1.dot(p)
        if abs(det) < 1e-14 { return nil }
        let inv = 1.0 / det
        let s = ro - a
        let u = s.dot(p) * inv
        if u < 0 || u > 1 { return nil }
        let q = s.cross(e1)
        let v = rd.dot(q) * inv
        if v < 0 || u + v > 1 { return nil }
        let t = e2.dot(q) * inv
        if t < tMin || t > tMax { return nil }
        return (t, u, v)
    }

    /// 三角形 k の重心座標 (u,v) での UV
    @inline(__always)
    private func uvAt(_ k: Int, _ u: Double, _ v: Double) -> SIMD2<Double> {
        guard !uv.isEmpty else { return SIMD2(0, 0) }
        let w = 1 - u - v
        let t0 = uv[Int(idx[3 * k])], t1 = uv[Int(idx[3 * k + 1])], t2 = uv[Int(idx[3 * k + 2])]
        return SIMD2(w * Double(t0.x) + u * Double(t1.x) + v * Double(t2.x),
                     w * Double(t0.y) + u * Double(t1.y) + v * Double(t2.y))
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        guard !nodes.isEmpty else { return nil }
        let ro = ray.origin, rd = ray.direction
        let o = f3(ro)
        let d = f3(rd)
        let inv = SIMD3<Float>(1 / d.x, 1 / d.y, 1 / d.z)
        let tMinF = Float(tMin)

        var best = tMax
        var bestTri = -1
        var bu = 0.0, bv = 0.0

        if boxEnter(nodes[0], o, inv, tMinF, Float(best)) == .infinity { return nil }

        withUnsafeTemporaryAllocation(of: Int32.self, capacity: 128) { stack in
            var sp = 0
            var ni = 0
            while true {
                let node = nodes[ni]
                if node.count > 0 {
                    // 葉: 中の三角形を全部調べる
                    let s = Int(node.start)
                    for k in s..<(s + Int(node.count)) {
                        guard let r = intersect(k, ro, rd, tMin, best) else { continue }
                        let (t, u, v) = r
                        // 透明部分 (切り抜き) なら当たらなかったことにする
                        if let det = details[Int(triMat[k])], det.hasCutout {
                            let tuv = uvAt(k, u, v)
                            if det.isCutout(u: tuv.x, v: tuv.y) { continue }
                        }
                        best = t; bestTri = k; bu = u; bv = v
                    }
                } else {
                    // 内部ノード: 近い子から調べ、遠い子は後回し (スタックへ)
                    var near = ni + 1, far = Int(node.start)
                    var tn = boxEnter(nodes[near], o, inv, tMinF, Float(best))
                    var tf = boxEnter(nodes[far], o, inv, tMinF, Float(best))
                    if tf < tn { swap(&near, &far); swap(&tn, &tf) }
                    if tn != .infinity {
                        if tf != .infinity && sp < 128 { stack[sp] = Int32(far); sp += 1 }
                        ni = near
                        continue
                    }
                }
                if sp == 0 { break }
                sp -= 1
                ni = Int(stack[sp])
            }
        }

        guard bestTri >= 0 else { return nil }
        return makeRecord(bestTri, best, bu, bv, ray)
    }

    /// 命中した三角形から、法線・UV・材質を補間して HitRecord を作る
    private func makeRecord(_ k: Int, _ t: Double, _ u: Double, _ v: Double, _ ray: Ray) -> HitRecord {
        let i0 = Int(idx[3 * k]), i1 = Int(idx[3 * k + 1]), i2 = Int(idx[3 * k + 2])
        let a = d3(pos[i0]), b = d3(pos[i1]), c = d3(pos[i2])
        let w = 1 - u - v
        var gn = (b - a).cross(c - a)
        gn = gn.lengthSquared > 0 ? gn.normalized : Vec3(0, 1, 0)

        // 頂点法線の補間 (スムースシェーディング)
        var n = gn
        if !nrm.isEmpty {
            let s = w * d3(nrm[i0]) + u * d3(nrm[i1]) + v * d3(nrm[i2])
            if s.lengthSquared > 1e-18 { n = s.normalized }
        }
        let tuv = uvAt(k, u, v)
        let mi = Int(triMat[k])

        // 法線マップ: 接線 (T)・従接線 (B)・法線 (N) の座標系で、テクスチャの向きに法線を傾ける
        if let det = details[mi], det.hasNormalMap, let tn = det.tangentNormal(u: tuv.x, v: tuv.y) {
            var T = Vec3.zero
            var sign = 1.0
            if !tan.isEmpty {
                let t4 = w * d4(tan[i0]) + u * d4(tan[i1]) + v * d4(tan[i2])
                T = Vec3(t4.x, t4.y, t4.z)
                sign = t4.w < 0 ? -1 : 1
            }
            if T.lengthSquared < 1e-12 && !uv.isEmpty {
                // 接線データが無い → 三角形の UV の変化から求める
                let t0 = d2(uv[i0]), t1 = d2(uv[i1]), t2 = d2(uv[i2])
                let dp1 = b - a, dp2 = c - a, duv1 = t1 - t0, duv2 = t2 - t0
                let r = duv1.x * duv2.y - duv1.y * duv2.x
                if abs(r) > 1e-14 {
                    T = (dp1 * duv2.y - dp2 * duv1.y) / r
                    let bDown = (dp2 * duv1.x - dp1 * duv2.x) / r      // v が増える向き (画像の下向き)
                    // glTF の法線マップは「画像の上向き」が +Y なので、v の逆向きを従接線とする
                    sign = n.cross(T).dot(-bDown) < 0 ? -1 : 1
                }
            }
            T = T - n * n.dot(T)                                       // 法線と直交させる
            if T.lengthSquared > 1e-12 {
                T = T.normalized
                let B = n.cross(T) * sign
                let mapped = T * tn.x + B * tn.y + n * tn.z
                if mapped.lengthSquared > 1e-12 { n = mapped.normalized }
            }
        }

        var rec = HitRecord(t: t, point: ray.at(t), normal: n, u: tuv.x, v: tuv.y,
                            frontFace: true, material: materials[mi])
        // 表裏は面そのものの向きで決め、補間法線をそちら側にそろえる
        let front = ray.direction.dot(gn) < 0
        let nn = n.dot(gn) < 0 ? -n : n
        rec.frontFace = front
        rec.normal = front ? nn : -nn
        return rec
    }

    func boundingBox() -> AABB? {
        guard let r = nodes.first else { return nil }
        let pad = Vec3(repeating: 1e-4)
        return AABB(min: d3(r.bmin) - pad, max: d3(r.bmax) + pad)
    }
}
