import Foundation
import simd

// =====================================================================
// Voxel.swift  — ボクセル (立方体のマス目で作る立体)
// ---------------------------------------------------------------------
// 【学習ポイント】
//   ・ボクセル = 3次元の格子の1マス (3Dのピクセル)。マインクラフトの世界と同じ。
//   ・各マスに「空 / 材質の番号」を入れた3次元配列で形を表す。
//   ・描画は 3D-DDA (Amanatides & Woo 法):
//       レイが通るマスを 1 つずつ順番にたどる。
//         tMax = 次にマスの境界 (X/Y/Z 面) を越える時刻
//         tDelta = 1マス進むのに必要な時間
//       X/Y/Z のうち tMax が一番小さい軸の方向に 1 マス進む、を繰り返し、
//       中身のあるマスに入った瞬間が命中。入ってきた面が法線になる。
//     全部の三角形を調べるより圧倒的に速く、何百万マスでも描けます。
// =====================================================================

final class VoxelGrid: Hittable {
    let nx: Int, ny: Int, nz: Int
    let cell: Double
    let origin: Vec3          // 格子の最小コーナー (全体は原点中心)
    let cells: [Int16]        // マスごとの材質番号。-1 = 空
    let materials: [Material]

    init(nx: Int, ny: Int, nz: Int, cell: Double, cells: [Int16], materials: [Material]) {
        self.nx = nx; self.ny = ny; self.nz = nz
        self.cell = cell
        self.cells = cells
        self.materials = materials
        self.origin = Vec3(-Double(nx), -Double(ny), -Double(nz)) * cell / 2
    }

    private func index(_ x: Int, _ y: Int, _ z: Int) -> Int { (y * nz + z) * nx + x }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        let dims = SIMD3<Int>(nx, ny, nz)
        let boxMin = origin
        let boxMax = origin + Vec3(Double(nx), Double(ny), Double(nz)) * cell

        // 1) レイを格子全体の箱で切り取る (入る時刻 t0 / 出る時刻 t1)
        var t0 = tMin, t1 = tMax
        var enterAxis = -1            // どの面から入ったか (0=X,1=Y,2=Z, -1=内側から開始)
        var enterSign = 0.0           // その面の外向き法線の符号
        for i in 0..<3 {
            let d = ray.direction[i], o = ray.origin[i]
            if abs(d) < 1e-12 {
                if o < boxMin[i] || o > boxMax[i] { return nil }
                continue
            }
            var a = (boxMin[i] - o) / d, b = (boxMax[i] - o) / d
            if a > b { swap(&a, &b) }
            if a > t0 { t0 = a; enterAxis = i; enterSign = d > 0 ? -1 : 1 }
            if b < t1 { t1 = b }
        }
        if t0 > t1 { return nil }

        // 2) 開始マスと、DDA の準備
        let p = ray.at(t0)
        var idx = SIMD3<Int>(0, 0, 0)
        var step = SIMD3<Int>(0, 0, 0)
        var tNext = SIMD3<Double>(Double.infinity, Double.infinity, Double.infinity)
        var tDelta = SIMD3<Double>(Double.infinity, Double.infinity, Double.infinity)
        for i in 0..<3 {
            let k = Int(((p[i] - origin[i]) / cell).rounded(.down))
            idx[i] = max(0, min(dims[i] - 1, k))
            let d = ray.direction[i]
            if abs(d) > 1e-12 {
                step[i] = d > 0 ? 1 : -1
                let boundary = origin[i] + Double(idx[i] + (d > 0 ? 1 : 0)) * cell
                tNext[i] = (boundary - ray.origin[i]) / d
                tDelta[i] = cell / abs(d)
            }
        }

        // 3) マスを 1 つずつたどる
        var t = t0
        var lastAxis = enterAxis, lastSign = enterSign
        while true {
            let m = cells[index(idx.x, idx.y, idx.z)]
            if m >= 0 {
                var n: Vec3
                if lastAxis >= 0 { n = .zero; n[lastAxis] = lastSign }
                else { n = -ray.direction.normalized }       // 内部から始まった場合
                let hp = ray.at(t)
                // 面の上の位置を UV にする (0〜1)
                let ax = lastAxis >= 0 ? lastAxis : 1
                let a1 = (ax + 1) % 3, a2 = (ax + 2) % 3
                let u = ((hp[a1] - origin[a1]) / cell).truncatingRemainder(dividingBy: 1)
                let v = ((hp[a2] - origin[a2]) / cell).truncatingRemainder(dividingBy: 1)
                var rec = HitRecord(t: t, point: hp, normal: n, u: abs(u), v: abs(v), frontFace: true,
                                    material: materials[Int(m)])
                rec.setFaceNormal(ray: ray, outwardNormal: n)
                return rec
            }
            // 境界が一番近い軸へ 1 マス進む
            var axis = 0
            if tNext.y < tNext[axis] { axis = 1 }
            if tNext.z < tNext[axis] { axis = 2 }
            t = tNext[axis]
            if t > t1 { return nil }
            idx[axis] += step[axis]
            if idx[axis] < 0 || idx[axis] >= dims[axis] { return nil }
            tNext[axis] += tDelta[axis]
            lastAxis = axis
            lastSign = -Double(step[axis])                   // 入ってきた面の外向き = 進行方向の逆
        }
    }

    func boundingBox() -> AABB? {
        let size = Vec3(Double(nx), Double(ny), Double(nz)) * cell
        return AABB(min: origin, max: origin + size)
    }
}

// MARK: - JSON (VoxelConfig) から格子を作る
enum VoxelBuilder {
    static func build(_ cfg: VoxelConfig, materials: [String: Material], fallback: Material) -> Hittable? {
        let ny = cfg.layers.count
        guard ny > 0 else { return nil }
        let nz = cfg.layers.map { $0.count }.max() ?? 0
        let nx = cfg.layers.flatMap { $0 }.map { $0.count }.max() ?? 0
        guard nz > 0, nx > 0 else { return nil }

        // 文字 → 材質番号。palette に無い文字は fallback (オブジェクト自身の材質)
        var mats: [Material] = [fallback]
        var charToIndex: [Character: Int16] = [:]
        for (ch, name) in cfg.palette ?? [:] {
            guard let c = ch.first, let m = materials[name] else { continue }
            charToIndex[c] = Int16(mats.count)
            mats.append(m)
        }

        var cells = [Int16](repeating: -1, count: nx * ny * nz)
        var filled = 0
        for (y, layer) in cfg.layers.enumerated() {
            for (z, row) in layer.enumerated() {
                for (x, ch) in row.enumerated() where ch != " " && ch != "." {
                    cells[(y * nz + z) * nx + x] = charToIndex[ch] ?? 0
                    filled += 1
                }
            }
        }
        print(loc("🧱 ボクセル: \(nx)×\(ny)×\(nz) マス, 中身 \(filled)"))
        if filled == 0 { return nil }
        return VoxelGrid(nx: nx, ny: ny, nz: nz, cell: cfg.cellSize, cells: cells, materials: mats)
    }
}
