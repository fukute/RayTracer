import Foundation
import simd

// =====================================================================
// Mesh.swift  — ポリゴンメッシュ (OBJ / STL) の読み込みと描画
// ---------------------------------------------------------------------
// 【学習ポイント】
//   ・複雑な形は「三角形の集まり」で表すのが一般的 (ポリゴンメッシュ)。
//   ・OBJ は文字で書かれた形式:
//        v  x y z        頂点の位置
//        vt u v          テクスチャ座標
//        vn x y z        頂点の法線
//        f  1/1/1 2/2/2 3/3/3   面 (頂点番号は 1 始まり。負数は「後ろから数える」)
//     4角形以上の面は、最初の頂点を共有する三角形に分割 (ファン分割) します。
//   ・STL は三角形だけの単純な形式 (ASCII / バイナリの両方に対応)。
//   ・見た目をなめらかにするには「頂点ごとの法線」を面の内側で補間します
//     (スムースシェーディング)。法線が無いファイルは、頂点を共有する面の
//     法線を平均して自動計算します。
//   ・何万枚もの三角形を高速に判定するため、BVH (BVHNode) でまとめます。
// =====================================================================

// MARK: - 三角形 (法線・UV の補間つき)
final class MeshTriangle: Hittable {
    private let a: Vec3, b: Vec3, c: Vec3
    private let n0: Vec3, n1: Vec3, n2: Vec3     // 頂点法線
    private let uv0: SIMD2<Double>, uv1: SIMD2<Double>, uv2: SIMD2<Double>
    private let geometricNormal: Vec3
    private let material: Material

    init(_ a: Vec3, _ b: Vec3, _ c: Vec3,
         normals: (Vec3, Vec3, Vec3)?,
         uvs: (SIMD2<Double>, SIMD2<Double>, SIMD2<Double>)?,
         material: Material) {
        self.a = a; self.b = b; self.c = c
        let gn = (b - a).cross(c - a).normalized
        geometricNormal = gn
        if let n = normals { n0 = n.0; n1 = n.1; n2 = n.2 } else { n0 = gn; n1 = gn; n2 = gn }
        if let t = uvs { uv0 = t.0; uv1 = t.1; uv2 = t.2 }
        else { uv0 = SIMD2(0, 0); uv1 = SIMD2(1, 0); uv2 = SIMD2(0, 1) }
        self.material = material
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        // Möller–Trumbore 法 (Shapes.swift の Triangle と同じ)
        let e1 = b - a, e2 = c - a
        let p = ray.direction.cross(e2)
        let det = e1.dot(p)
        if abs(det) < 1e-14 { return nil }
        let inv = 1.0 / det
        let s = ray.origin - a
        let u = s.dot(p) * inv
        if u < 0 || u > 1 { return nil }
        let q = s.cross(e1)
        let v = ray.direction.dot(q) * inv
        if v < 0 || u + v > 1 { return nil }
        let t = e2.dot(q) * inv
        if t < tMin || t > tMax { return nil }

        // 重心座標 (w, u, v) で頂点の法線・UV を補間
        let w = 1 - u - v
        var n = (w * n0 + u * n1 + v * n2)
        n = n.lengthSquared > 1e-18 ? n.normalized : geometricNormal
        let uv = w * uv0 + u * uv1 + v * uv2
        var rec = HitRecord(t: t, point: ray.at(t), normal: n, u: uv.x, v: uv.y, frontFace: true, material: material)
        // 表裏の判定は「面そのものの向き」で行う (補間法線だと縁で裏返ることがあるため)
        let front = ray.direction.dot(geometricNormal) < 0
        rec.frontFace = front
        // 補間法線を、面の向きと同じ側に揃える
        let nn = n.dot(geometricNormal) < 0 ? -n : n
        rec.normal = front ? nn : -nn
        return rec
    }

    func boundingBox() -> AABB? {
        let pad = Vec3(repeating: 1e-4)
        let lo = Vec3(min(a.x, b.x, c.x), min(a.y, b.y, c.y), min(a.z, b.z, c.z))
        let hi = Vec3(max(a.x, b.x, c.x), max(a.y, b.y, c.y), max(a.z, b.z, c.z))
        return AABB(min: lo - pad, max: hi + pad)
    }
}

// MARK: - ファイル読み込み
/// 読み込んだ直後の素のデータ (位置・法線・UV と、面の頂点番号)
struct RawMesh {
    var positions: [Vec3] = []
    var normals: [Vec3] = []
    var uvs: [SIMD2<Double>] = []
    /// 三角形ごとの頂点番号 (v: 位置, t: UV, n: 法線)。無いものは -1。
    var tris: [(v: [Int], t: [Int], n: [Int])] = []
}

enum MeshLoader {

    static func load(_ url: URL) -> RawMesh? {
        switch url.pathExtension.lowercased() {
        case "obj": return loadOBJ(url)
        case "stl": return loadSTL(url)
        default:
            print(loc("⚠️ 未対応のメッシュ形式: \(url.lastPathComponent) (.obj / .stl に対応)"))
            return nil
        }
    }

    // ---------------- OBJ ----------------
    static func loadOBJ(_ url: URL) -> RawMesh? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            print(loc("⚠️ OBJ を読めません: \(url.path)"))
            return nil
        }
        var m = RawMesh()
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let tok = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let head = tok.first else { continue }
            switch head {
            case "v":
                if tok.count >= 4, let x = Double(tok[1]), let y = Double(tok[2]), let z = Double(tok[3]) {
                    m.positions.append(Vec3(x, y, z))
                }
            case "vn":
                if tok.count >= 4, let x = Double(tok[1]), let y = Double(tok[2]), let z = Double(tok[3]) {
                    m.normals.append(Vec3(x, y, z).normalized)
                }
            case "vt":
                if tok.count >= 3, let u = Double(tok[1]), let v = Double(tok[2]) {
                    m.uvs.append(SIMD2(u, v))
                }
            case "f":
                // "v", "v/t", "v//n", "v/t/n" のどれでも読む
                var corners: [(Int, Int, Int)] = []
                for part in tok.dropFirst() {
                    let f = part.split(separator: "/", omittingEmptySubsequences: false)
                    func idx(_ i: Int, _ count: Int) -> Int {
                        guard i < f.count, let k = Int(f[i]) else { return -1 }
                        return k > 0 ? k - 1 : count + k            // 負数は末尾からの相対指定
                    }
                    corners.append((idx(0, m.positions.count), idx(1, m.uvs.count), idx(2, m.normals.count)))
                }
                if corners.count >= 3 {
                    for i in 1..<(corners.count - 1) {              // ファン分割
                        let c = [corners[0], corners[i], corners[i + 1]]
                        m.tris.append((c.map { $0.0 }, c.map { $0.1 }, c.map { $0.2 }))
                    }
                }
            default: break
            }
        }
        return m.positions.isEmpty ? nil : m
    }

    // ---------------- STL ----------------
    static func loadSTL(_ url: URL) -> RawMesh? {
        guard let data = try? Data(contentsOf: url), data.count > 15 else { return nil }
        var m = RawMesh()

        func addTri(_ a: Vec3, _ b: Vec3, _ c: Vec3) {
            let base = m.positions.count
            m.positions += [a, b, c]
            m.tris.append(([base, base + 1, base + 2], [-1, -1, -1], [-1, -1, -1]))
        }

        // バイナリ STL かの判定: 80バイトのヘッダ + 4バイトの三角形数 + 50バイト×数 = 全体の大きさ
        if data.count >= 84 {
            let count = data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 80, as: UInt32.self)) }
            if 84 + 50 * count == data.count {
                data.withUnsafeBytes { raw in
                    func f(_ off: Int) -> Double { Double(raw.loadUnaligned(fromByteOffset: off, as: Float.self)) }
                    for i in 0..<count {
                        let o = 84 + 50 * i + 12                    // 先頭12バイトは法線 (使わない)
                        addTri(Vec3(f(o), f(o + 4), f(o + 8)),
                               Vec3(f(o + 12), f(o + 16), f(o + 20)),
                               Vec3(f(o + 24), f(o + 28), f(o + 32)))
                    }
                }
                return m.tris.isEmpty ? nil : m
            }
        }
        // ASCII STL: "vertex x y z" の行が3つで1三角形
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var buf: [Vec3] = []
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let tok = line.split(separator: " ", omittingEmptySubsequences: true)
            if tok.count >= 4, tok[0] == "vertex",
               let x = Double(tok[1]), let y = Double(tok[2]), let z = Double(tok[3]) {
                buf.append(Vec3(x, y, z))
                if buf.count == 3 { addTri(buf[0], buf[1], buf[2]); buf.removeAll() }
            }
        }
        return m.tris.isEmpty ? nil : m
    }
}

// MARK: - メッシュを Hittable にする
enum MeshBuilder {

    static func url(_ cfg: MeshConfig, basePath: String) -> URL {
        // 相対パスは、シーン JSON のあるフォルダ基準で解く
        let path = (cfg.file as NSString).expandingTildeInPath
        return path.hasPrefix("/") ? URL(fileURLWithPath: path)
                                   : URL(fileURLWithPath: basePath).appendingPathComponent(path)
    }

    static func isGLTF(_ cfg: MeshConfig) -> Bool {
        let e = (cfg.file as NSString).pathExtension.lowercased()
        return e == "gltf" || e == "glb"
    }

    static func gltfOptions(_ cfg: MeshConfig, material: Material) -> GLTFLoader.Options {
        var opt = GLTFLoader.Options()
        opt.fit = cfg.fit
        opt.anchorBottom = (cfg.anchor ?? "center") == "bottom"
        opt.maxTextureSize = cfg.maxTextureSize ?? 2048
        opt.overrideMaterial = (cfg.useFileMaterials ?? true) ? nil : material
        opt.hideNodes = cfg.hideNodes ?? []
        opt.animationIndex = (cfg.playAnimation ?? true) ? (cfg.animationIndex ?? 0) : nil
        opt.animationSpeed = cfg.animationSpeed ?? 1
        opt.loop = cfg.loop ?? true
        return opt
    }

    /// glTF のアニメーションが動くか (動くなら長さ [秒、速さ反映済み])
    static func gltfAnimationDuration(_ cfg: MeshConfig, basePath: String, material: Material) -> Double? {
        guard let a = animatedGLTF(cfg, basePath: basePath, material: material) else { return nil }
        return a.duration / max(a.speed, 1e-6)
    }

    /// 動きのある glTF なら、読み込み結果 (使い回し) を返す
    static func animatedGLTF(_ cfg: MeshConfig, basePath: String, material: Material) -> GLTFAsset? {
        guard isGLTF(cfg), cfg.playAnimation ?? true,
              let a = try? GLTFLoader.asset(url: url(cfg, basePath: basePath), options: gltfOptions(cfg, material: material)),
              a.isAnimated else { return nil }
        return a
    }

    /// time: glTF のアニメーションを再生する時刻 (秒)
    static func build(_ cfg: MeshConfig, basePath: String, material: Material, time: Double = 0,
                      extras: ((GLTFLoader.Extras) -> Void)? = nil) -> Hittable? {
        let url = url(cfg, basePath: basePath)
        // glTF / GLB は材質・テクスチャも含むので専用ローダーへ
        if isGLTF(cfg) {
            return GLTFLoader.load(url: url, options: gltfOptions(cfg, material: material), time: time, extras: extras)
        }
        guard var raw = MeshLoader.load(url) else { return nil }

        // --- fit: 最大幅を指定の大きさにそろえて原点中心へ (拾ってきたモデルの大きさ合わせ用) ---
        if let target = cfg.fit, target > 0 {
            var lo = raw.positions[0], hi = raw.positions[0]
            for p in raw.positions {
                lo = Vec3(min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z))
                hi = Vec3(max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z))
            }
            let ext = hi - lo
            let s = target / max(ext.x, max(ext.y, ext.z), 1e-12)
            var center = (lo + hi) / 2
            if (cfg.anchor ?? "center") == "bottom" { center.y = lo.y }   // 底面を y=0 に置く
            raw.positions = raw.positions.map { ($0 - center) * s }
        }

        // --- 法線が無ければ、頂点を共有する面の法線を平均して作る (スムースシェーディング) ---
        var vertexNormals: [Vec3] = []
        if raw.normals.isEmpty && (cfg.smooth ?? true) {
            vertexNormals = Array(repeating: .zero, count: raw.positions.count)
            for t in raw.tris where t.v.allSatisfy({ $0 >= 0 && $0 < raw.positions.count }) {
                let a = raw.positions[t.v[0]], b = raw.positions[t.v[1]], c = raw.positions[t.v[2]]
                let fn = (b - a).cross(c - a)               // 長さ = 面積の2倍 → 面積で重み付けされる
                for i in t.v { vertexNormals[i] += fn }
            }
            vertexNormals = vertexNormals.map { $0.lengthSquared > 1e-18 ? $0.normalized : Vec3(0, 1, 0) }
        }

        // --- TriangleMesh (配列まとめ型の高速メッシュ) に詰める ---
        // OBJ は「位置・UV・法線」の番号が別々なので、三角形の角ごとに頂点を作る
        var fp: [SIMD3<Float>] = [], fn: [SIMD3<Float>] = [], ft: [SIMD2<Float>] = []
        var ix: [UInt32] = []
        fp.reserveCapacity(raw.tris.count * 3); fn.reserveCapacity(raw.tris.count * 3)
        let P = raw.positions
        let hasUV = !raw.uvs.isEmpty
        func f3(_ v: Vec3) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }
        for t in raw.tris {
            guard t.v.allSatisfy({ $0 >= 0 && $0 < P.count }) else { continue }
            let a = P[t.v[0]], b = P[t.v[1]], c = P[t.v[2]]
            let face = (b - a).cross(c - a)
            if face.lengthSquared < 1e-24 { continue }                    // 面積ゼロは捨てる
            for corner in 0..<3 {
                ix.append(UInt32(fp.count))
                fp.append(f3(P[t.v[corner]]))
                let ni = t.n[corner], vi = t.v[corner], ti = t.t[corner]
                if ni >= 0 && ni < raw.normals.count { fn.append(f3(raw.normals[ni])) }
                else if !vertexNormals.isEmpty { fn.append(f3(vertexNormals[vi])) }
                else { fn.append(f3(face.normalized)) }
                if hasUV {
                    let uv = (ti >= 0 && ti < raw.uvs.count) ? raw.uvs[ti] : SIMD2<Double>(0, 0)
                    ft.append(SIMD2<Float>(Float(uv.x), Float(uv.y)))
                }
            }
        }
        let triCount = ix.count / 3
        print(loc("🔷 メッシュ読み込み: \(url.lastPathComponent)  頂点 \(P.count) / 三角形 \(triCount)"))
        if triCount == 0 { return nil }
        return TriangleMesh(positions: fp, normals: fn, uvs: hasUV ? ft : [], tangents: [],
                            indices: ix, triangleMaterials: [], materials: [material])
    }
}
