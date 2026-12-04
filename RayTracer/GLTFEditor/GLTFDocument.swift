import Foundation
import simd

// =====================================================================
// GLTFDocument.swift  — 編集用の glTF データ
// ---------------------------------------------------------------------
// 【設計】
//   glTF の JSON を「辞書のまま」保持し、必要な所だけ書き換えます。
//   こうすると、このエディタが知らない拡張機能や項目 (アニメーション・スキン等) も
//   消さずにそのまま保存できます (ロスの無い編集)。
//   バイナリ (頂点・画像) は buffers に Data として保持します。
//
//   保存時は、すべての buffer と外部画像を 1 つのバイナリにまとめ直します:
//     .glb  … JSON + バイナリを 1 ファイルに
//     .gltf … JSON + 同名の .bin (画像も .bin の中に入る) の 2 ファイル
// =====================================================================

final class GLTFDocument {

    enum DocError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    /// glTF の JSON 全体 (編集対象)
    var json: [String: Any]
    /// バイナリデータ (json["buffers"][i] に対応)
    var buffers: [Data]
    /// 元のファイル (相対パスの画像などを探す基準)
    private(set) var sourceURL: URL
    var baseDir: URL { sourceURL.deletingLastPathComponent() }
    /// 新規作成でまだ保存していない文書か
    private(set) var isUntitled = false

    /// 空の文書を作る (新規作成)
    init() {
        json = ["asset": ["version": "2.0", "generator": "RayTracer glTF Editor"],
                "scene": 0, "scenes": [["nodes": [Int]()]]]
        buffers = []
        sourceURL = FileManager.default.temporaryDirectory.appendingPathComponent("untitled.gltf")
        isUntitled = true
    }

    // MARK: - 小道具 (JSON の値の取り出し)
    static func int(_ a: Any?) -> Int? { (a as? NSNumber)?.intValue }
    static func dbl(_ a: Any?) -> Double? { (a as? NSNumber)?.doubleValue }
    static func dbls(_ a: Any?) -> [Double]? { (a as? [Any])?.compactMap { dbl($0) } }
    static func dict(_ a: Any?) -> [String: Any]? { a as? [String: Any] }
    static func dicts(_ a: Any?) -> [[String: Any]] { (a as? [Any])?.compactMap { $0 as? [String: Any] } ?? [] }

    // MARK: - 読み込み
    init(url: URL) throws {
        sourceURL = url
        let fileData = try Data(contentsOf: url)
        var jsonData = fileData
        var glbBin: Data? = nil
        // .glb: "glTF" ヘッダ → JSON チャンク / BIN チャンク
        if fileData.count >= 20,
           fileData.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }) == 0x4654_6C67 {
            var off = 12
            var j: Data? = nil
            while off + 8 <= fileData.count {
                let len = Int(fileData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt32.self) })
                let type = fileData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off + 4, as: UInt32.self) }
                let s = off + 8, e = min(fileData.count, s + len)
                if type == 0x4E4F_534A { j = fileData.subdata(in: s..<e) }
                if type == 0x004E_4942 { glbBin = fileData.subdata(in: s..<e) }
                off = e
            }
            guard let jj = j else { throw DocError.message(loc("GLB に JSON がありません")) }
            jsonData = jj
        }
        guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw DocError.message(loc("glTF の JSON を読めません"))
        }
        json = root
        buffers = []
        for b in GLTFDocument.dicts(root["buffers"]) {
            if let uri = b["uri"] as? String {
                guard let d = GLTFDocument.loadURI(uri, base: url.deletingLastPathComponent()) else {
                    throw DocError.message(loc("バッファを読めません: \(uri)"))
                }
                buffers.append(d)
            } else {
                buffers.append(glbBin ?? Data())
            }
        }
    }

    static func loadURI(_ uri: String, base: URL) -> Data? {
        if uri.hasPrefix("data:") {
            guard let r = uri.range(of: ";base64,") else { return nil }
            return Data(base64Encoded: String(uri[r.upperBound...]))
        }
        return try? Data(contentsOf: base.appendingPathComponent(uri.removingPercentEncoding ?? uri))
    }

    // MARK: - 配列の取り出し・書き戻し
    func array(_ key: String) -> [[String: Any]] { GLTFDocument.dicts(json[key]) }
    func setArray(_ key: String, _ value: [[String: Any]]) { json[key] = value }

    var nodes: [[String: Any]] { array("nodes") }
    var meshes: [[String: Any]] { array("meshes") }
    var materials: [[String: Any]] { array("materials") }

    func node(_ i: Int) -> [String: Any] { let n = nodes; return n.indices.contains(i) ? n[i] : [:] }
    func updateNode(_ i: Int, _ change: (inout [String: Any]) -> Void) {
        var n = nodes
        guard n.indices.contains(i) else { return }
        change(&n[i]); setArray("nodes", n)
    }
    func updateMaterial(_ i: Int, _ change: (inout [String: Any]) -> Void) {
        var m = materials
        guard m.indices.contains(i) else { return }
        change(&m[i]); setArray("materials", m)
    }

    // MARK: - ノードの木構造
    /// 表示するシーンの根ノード
    var rootNodes: [Int] {
        let scenes = array("scenes")
        let si = GLTFDocument.int(json["scene"]) ?? 0
        if scenes.indices.contains(si), let ns = scenes[si]["nodes"] as? [Any] {
            return ns.compactMap { GLTFDocument.int($0) }
        }
        var isChild = Set<Int>()
        for n in nodes { for c in children(of: n) { isChild.insert(c) } }
        return (0..<nodes.count).filter { !isChild.contains($0) }
    }

    func children(of n: [String: Any]) -> [Int] { (n["children"] as? [Any] ?? []).compactMap { GLTFDocument.int($0) } }
    func children(_ i: Int) -> [Int] { children(of: node(i)) }

    /// 親ノードの番号 (根なら nil)
    func parent(of i: Int) -> Int? {
        for (pi, n) in nodes.enumerated() where children(of: n).contains(i) { return pi }
        return nil
    }

    func nodeName(_ i: Int) -> String {
        if let s = node(i)["name"] as? String, !s.isEmpty { return s }
        return "Node \(i)"
    }

    // MARK: - 位置・回転・拡大 (TRS)
    struct TRS {
        var t = SIMD3<Double>(0, 0, 0)
        var r = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var s = SIMD3<Double>(1, 1, 1)
        var matrix: simd_double4x4 {
            var T = matrix_identity_double4x4
            T.columns.3 = SIMD4(t.x, t.y, t.z, 1)
            return T * simd_double4x4(r) * simd_double4x4(diagonal: SIMD4(s.x, s.y, s.z, 1))
        }
    }

    /// ノードの TRS。matrix で書かれている場合は分解する。
    func trs(_ i: Int) -> TRS {
        let n = node(i)
        var out = TRS()
        if let m = GLTFDocument.dbls(n["matrix"]), m.count == 16 {
            let c0 = SIMD3(m[0], m[1], m[2]), c1 = SIMD3(m[4], m[5], m[6]), c2 = SIMD3(m[8], m[9], m[10])
            out.t = SIMD3(m[12], m[13], m[14])
            var sx = simd_length(c0)
            let sy = simd_length(c1), sz = simd_length(c2)
            if simd_dot(simd_cross(c0, c1), c2) < 0 { sx = -sx }       // 鏡映 (裏返し) を含む場合
            out.s = SIMD3(sx, sy, sz)
            if abs(sx) > 1e-12 && sy > 1e-12 && sz > 1e-12 {
                out.r = simd_quatd(simd_double3x3(c0 / sx, c1 / sy, c2 / sz)).normalized
            }
            return out
        }
        if let t = GLTFDocument.dbls(n["translation"]), t.count == 3 { out.t = SIMD3(t[0], t[1], t[2]) }
        if let q = GLTFDocument.dbls(n["rotation"]), q.count == 4 { out.r = simd_quatd(ix: q[0], iy: q[1], iz: q[2], r: q[3]).normalized }
        if let s = GLTFDocument.dbls(n["scale"]), s.count == 3 { out.s = SIMD3(s[0], s[1], s[2]) }
        return out
    }

    /// TRS を書き込む (matrix 表記は消して translation / rotation / scale で保存)
    func setTRS(_ i: Int, _ v: TRS) {
        updateNode(i) { n in
            n.removeValue(forKey: "matrix")
            n["translation"] = [v.t.x, v.t.y, v.t.z]
            let q = v.r.normalized
            n["rotation"] = [q.imag.x, q.imag.y, q.imag.z, q.real]
            n["scale"] = [v.s.x, v.s.y, v.s.z]
        }
    }

    /// 根からこのノードまでの行列 (ワールド行列)
    func worldMatrix(_ i: Int) -> simd_double4x4 {
        var chain: [Int] = [i]
        var cur = i
        var guardCount = 0
        while let p = parent(of: cur), guardCount < 1000 { chain.append(p); cur = p; guardCount += 1 }
        var m = matrix_identity_double4x4
        for k in chain.reversed() { m = m * trs(k).matrix }
        return m
    }

    // MARK: - オイラー角 (度) ⇔ クォータニオン   R = Rz · Ry · Rx
    static func quat(fromEulerDegrees e: SIMD3<Double>) -> simd_quatd {
        let r = e * .pi / 180
        let qx = simd_quatd(angle: r.x, axis: SIMD3(1, 0, 0))
        let qy = simd_quatd(angle: r.y, axis: SIMD3(0, 1, 0))
        let qz = simd_quatd(angle: r.z, axis: SIMD3(0, 0, 1))
        return (qz * qy * qx).normalized
    }

    static func eulerDegrees(from q: simd_quatd) -> SIMD3<Double> {
        let m = simd_double3x3(q)
        let sb = -max(-1, min(1, m.columns.0.z))
        let beta = asin(sb)
        var alpha: Double, gamma: Double
        if abs(cos(beta)) > 1e-6 {
            alpha = atan2(m.columns.1.z, m.columns.2.z)
            gamma = atan2(m.columns.0.y, m.columns.0.x)
        } else {                                                   // ジンバルロック
            alpha = atan2(-m.columns.2.y, m.columns.1.y)
            gamma = 0
        }
        return SIMD3(alpha, beta, gamma) * 180 / .pi
    }

    // MARK: - ノードの削除・複製・名前
    /// ノードを親 (またはシーンの根) から外す。データ自体は残るが、どこからも参照されなくなる。
    func detachNode(_ i: Int) {
        var ns = nodes
        for k in ns.indices {
            if let ch = ns[k]["children"] as? [Any] {
                let kept = ch.compactMap { GLTFDocument.int($0) }.filter { $0 != i }
                if kept.isEmpty { ns[k].removeValue(forKey: "children") } else { ns[k]["children"] = kept }
            }
        }
        setArray("nodes", ns)
        var scenes = array("scenes")
        for k in scenes.indices {
            if let rn = scenes[k]["nodes"] as? [Any] {
                scenes[k]["nodes"] = rn.compactMap { GLTFDocument.int($0) }.filter { $0 != i }
            }
        }
        if !scenes.isEmpty { setArray("scenes", scenes) }
    }

    /// ノードを子ごと複製して、同じ親の下に追加する。新しいノード番号を返す。
    /// (メッシュ・材質は元と共有する)
    @discardableResult
    func duplicateNode(_ i: Int) -> Int? {
        var ns = nodes
        guard ns.indices.contains(i) else { return nil }
        func copy(_ k: Int) -> Int {
            var n = ns[k]
            let kids = children(of: n).filter { ns.indices.contains($0) }
            n.removeValue(forKey: "children")
            if let name = n["name"] as? String { n["name"] = name + loc(" (コピー)") }
            let newIndex = ns.count
            ns.append(n)
            let newKids = kids.map { copy($0) }
            if !newKids.isEmpty { ns[newIndex]["children"] = newKids }
            return newIndex
        }
        let newRoot = copy(i)
        setArray("nodes", ns)
        if let p = parent(of: i) {
            updateNode(p) { $0["children"] = (($0["children"] as? [Any]) ?? []) + [newRoot] }
        } else {
            var scenes = array("scenes")
            let si = GLTFDocument.int(json["scene"]) ?? 0
            if scenes.indices.contains(si) {
                scenes[si]["nodes"] = ((scenes[si]["nodes"] as? [Any]) ?? []) + [newRoot]
                setArray("scenes", scenes)
            }
        }
        return newRoot
    }

    func renameNode(_ i: Int, _ name: String) { updateNode(i) { $0["name"] = name } }

    // MARK: - 数値データ (accessor) の読み出し
    private func view(_ i: Int) -> (data: Data, offset: Int, stride: Int?, length: Int)? {
        let bvs = array("bufferViews")
        guard bvs.indices.contains(i) else { return nil }
        let bv = bvs[i]
        let bi = GLTFDocument.int(bv["buffer"]) ?? 0
        guard buffers.indices.contains(bi) else { return nil }
        return (buffers[bi], GLTFDocument.int(bv["byteOffset"]) ?? 0, GLTFDocument.int(bv["byteStride"]),
                GLTFDocument.int(bv["byteLength"]) ?? 0)
    }

    /// accessor を Float 配列で読む (成分数 comps 個ずつ)
    func readFloats(_ ai: Int) -> (values: [Float], comps: Int, count: Int)? {
        let accs = array("accessors")
        guard accs.indices.contains(ai) else { return nil }
        let a = accs[ai]
        guard let count = GLTFDocument.int(a["count"]), let ct = GLTFDocument.int(a["componentType"]) else { return nil }
        let comps: Int
        switch a["type"] as? String {
        case "SCALAR": comps = 1
        case "VEC2": comps = 2
        case "VEC3": comps = 3
        case "VEC4": comps = 4
        default: return nil
        }
        let normalized = (a["normalized"] as? Bool) ?? false
        var out = [Float](repeating: 0, count: count * comps)
        guard let bvi = GLTFDocument.int(a["bufferView"]), let v = view(bvi) else { return (out, comps, count) }
        let size = (ct == 5120 || ct == 5121) ? 1 : ((ct == 5122 || ct == 5123) ? 2 : 4)
        let stride = v.stride ?? size * comps
        let base = v.offset + (GLTFDocument.int(a["byteOffset"]) ?? 0)
        v.data.withUnsafeBytes { raw in
            for i in 0..<count {
                let row = base + i * stride
                if row + size * comps > raw.count { break }
                for c in 0..<comps {
                    let o = row + c * size
                    var x: Float = 0
                    switch ct {
                    case 5126: x = raw.loadUnaligned(fromByteOffset: o, as: Float.self)
                    case 5121: let r = raw.loadUnaligned(fromByteOffset: o, as: UInt8.self); x = normalized ? Float(r) / 255 : Float(r)
                    case 5120: let r = raw.loadUnaligned(fromByteOffset: o, as: Int8.self); x = normalized ? max(Float(r) / 127, -1) : Float(r)
                    case 5123: let r = raw.loadUnaligned(fromByteOffset: o, as: UInt16.self); x = normalized ? Float(r) / 65535 : Float(r)
                    case 5122: let r = raw.loadUnaligned(fromByteOffset: o, as: Int16.self); x = normalized ? max(Float(r) / 32767, -1) : Float(r)
                    case 5125: x = Float(raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                    default: break
                    }
                    out[i * comps + c] = x
                }
            }
        }
        return (out, comps, count)
    }

    func readIndices(_ ai: Int) -> [UInt32]? {
        let accs = array("accessors")
        guard accs.indices.contains(ai) else { return nil }
        let a = accs[ai]
        guard let count = GLTFDocument.int(a["count"]), let ct = GLTFDocument.int(a["componentType"]),
              let bvi = GLTFDocument.int(a["bufferView"]), let v = view(bvi) else { return nil }
        let size = ct == 5121 ? 1 : (ct == 5123 ? 2 : 4)
        let stride = v.stride ?? size
        let base = v.offset + (GLTFDocument.int(a["byteOffset"]) ?? 0)
        var out = [UInt32](repeating: 0, count: count)
        v.data.withUnsafeBytes { raw in
            for i in 0..<count {
                let o = base + i * stride
                if o + size > raw.count { break }
                switch size {
                case 1: out[i] = UInt32(raw.loadUnaligned(fromByteOffset: o, as: UInt8.self))
                case 2: out[i] = UInt32(raw.loadUnaligned(fromByteOffset: o, as: UInt16.self))
                default: out[i] = raw.loadUnaligned(fromByteOffset: o, as: UInt32.self)
                }
            }
        }
        return out
    }

    /// 1 つのプリミティブの形 (ノードの変換をかける前のローカル座標)
    struct Primitive {
        var positions: [SIMD3<Float>]
        var normals: [SIMD3<Float>]
        var uvs: [SIMD2<Float>]
        var indices: [UInt32]
        var material: Int          // -1 = 指定なし
    }

    func primitive(mesh mi: Int, prim pi: Int) -> Primitive? {
        let ms = meshes
        guard ms.indices.contains(mi) else { return nil }
        let prims = GLTFDocument.dicts(ms[mi]["primitives"])
        guard prims.indices.contains(pi) else { return nil }
        let p = prims[pi]
        let mode = GLTFDocument.int(p["mode"]) ?? 4
        guard mode == 4 || mode == 5 || mode == 6,
              let attrs = GLTFDocument.dict(p["attributes"]),
              let pa = GLTFDocument.int(attrs["POSITION"]), let pos = readFloats(pa), pos.comps == 3 else { return nil }
        var out = Primitive(positions: [], normals: [], uvs: [], indices: [], material: GLTFDocument.int(p["material"]) ?? -1)
        out.positions = (0..<pos.count).map { SIMD3(pos.values[3 * $0], pos.values[3 * $0 + 1], pos.values[3 * $0 + 2]) }
        if let na = GLTFDocument.int(attrs["NORMAL"]), let n = readFloats(na), n.comps == 3, n.count == pos.count {
            out.normals = (0..<n.count).map { SIMD3(n.values[3 * $0], n.values[3 * $0 + 1], n.values[3 * $0 + 2]) }
        }
        if let ta = GLTFDocument.int(attrs["TEXCOORD_0"]), let t = readFloats(ta), t.comps == 2, t.count == pos.count {
            out.uvs = (0..<t.count).map { SIMD2(t.values[2 * $0], t.values[2 * $0 + 1]) }
        }
        var ind = GLTFDocument.int(p["indices"]).flatMap { readIndices($0) } ?? (0..<UInt32(pos.count)).map { $0 }
        if mode == 5, ind.count >= 3 {
            var l: [UInt32] = []
            for i in 0..<(ind.count - 2) { l += i % 2 == 0 ? [ind[i], ind[i + 1], ind[i + 2]] : [ind[i + 1], ind[i], ind[i + 2]] }
            ind = l
        } else if mode == 6, ind.count >= 3 {
            var l: [UInt32] = []
            for i in 1..<(ind.count - 1) { l += [ind[0], ind[i], ind[i + 1]] }
            ind = l
        }
        out.indices = ind.filter { Int($0) < pos.count }.count == ind.count ? ind : []
        return out
    }

    func primitiveCount(mesh mi: Int) -> Int {
        let ms = meshes
        return ms.indices.contains(mi) ? GLTFDocument.dicts(ms[mi]["primitives"]).count : 0
    }

    /// メッシュの三角形数 (accessor の count から概算、実データは読まない)
    func triangleCount(mesh mi: Int) -> Int {
        let ms = meshes, accs = array("accessors")
        guard ms.indices.contains(mi) else { return 0 }
        var total = 0
        for p in GLTFDocument.dicts(ms[mi]["primitives"]) {
            if let ii = GLTFDocument.int(p["indices"]), accs.indices.contains(ii) {
                total += (GLTFDocument.int(accs[ii]["count"]) ?? 0) / 3
            } else if let pa = GLTFDocument.int(GLTFDocument.dict(p["attributes"])?["POSITION"]), accs.indices.contains(pa) {
                total += (GLTFDocument.int(accs[pa]["count"]) ?? 0) / 3
            }
        }
        return total
    }

    // MARK: - 画像・テクスチャ
    /// 画像 i のバイト列
    func imageData(_ i: Int) -> Data? {
        let imgs = array("images")
        guard imgs.indices.contains(i) else { return nil }
        if let uri = imgs[i]["uri"] as? String { return GLTFDocument.loadURI(uri, base: baseDir) }
        if let bvi = GLTFDocument.int(imgs[i]["bufferView"]), let v = view(bvi), v.offset + v.length <= v.data.count {
            return v.data.subdata(in: v.offset..<(v.offset + v.length))
        }
        return nil
    }

    /// テクスチャ番号 → 画像番号
    func imageIndex(texture ti: Int) -> Int? {
        let texs = array("textures")
        guard texs.indices.contains(ti) else { return nil }
        if let s = GLTFDocument.int(texs[ti]["source"]) { return s }
        if let e = GLTFDocument.dict(texs[ti]["extensions"]), let w = GLTFDocument.dict(e["EXT_texture_webp"]) {
            return GLTFDocument.int(w["source"])
        }
        return nil
    }

    func imageName(_ i: Int) -> String {
        let imgs = array("images")
        guard imgs.indices.contains(i) else { return "?" }
        if let n = imgs[i]["name"] as? String, !n.isEmpty { return n }
        if let u = imgs[i]["uri"] as? String, !u.hasPrefix("data:") { return (u as NSString).lastPathComponent }
        return loc("画像 \(i)")
    }

    /// 画像ファイルを取り込み、新しいテクスチャ番号を返す (画像はバイナリに埋め込む)
    func addTexture(fromFile url: URL) throws -> Int {
        let data = try Data(contentsOf: url)
        let mime: String
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": mime = "image/jpeg"
        case "webp": mime = "image/webp"
        default: mime = "image/png"
        }
        let bi = addBuffer(data)
        var bvs = array("bufferViews")
        bvs.append(["buffer": bi, "byteOffset": 0, "byteLength": data.count])
        setArray("bufferViews", bvs)
        var imgs = array("images")
        imgs.append(["bufferView": bvs.count - 1, "mimeType": mime, "name": url.lastPathComponent])
        setArray("images", imgs)
        var texs = array("textures")
        texs.append(["source": imgs.count - 1])
        setArray("textures", texs)
        if mime == "image/webp" { addExtensionUsed("EXT_texture_webp", required: false) }
        return texs.count - 1
    }

    /// バイナリを 1 つ追加して buffer 番号を返す。
    /// (元に戻すで JSON だけ古くなり、データの方が多い場合は、番号がずれないよう空き枠を JSON に足す)
    func addBuffer(_ data: Data) -> Int {
        var bufs = array("buffers")
        while bufs.count < buffers.count { bufs.append(["byteLength": buffers[bufs.count].count]) }
        while buffers.count < bufs.count { buffers.append(Data()) }
        bufs.append(["byteLength": data.count])
        buffers.append(data)
        setArray("buffers", bufs)
        return bufs.count - 1
    }

    /// 頂点データ (Float の並び / インデックス) をまとめて 1 つの buffer に入れ、accessor を作る。
    /// 戻り値: 各配列の accessor 番号
    struct Stream { var bytes: Data; var count: Int; var type: String; var comps: Int; var componentType: Int
                            var target: Int; var minMax: ([Float], [Float])? }

    func addStreams(_ streams: [Stream]) -> [Int] {
        var data = Data()
        var offsets: [Int] = []
        for st in streams {
            while data.count % 4 != 0 { data.append(0) }
            offsets.append(data.count)
            data.append(st.bytes)
        }
        let bi = addBuffer(data)
        var bvs = array("bufferViews"), accs = array("accessors")
        var out: [Int] = []
        for (k, st) in streams.enumerated() {
            var bv: [String: Any] = ["buffer": bi, "byteOffset": offsets[k], "byteLength": st.bytes.count]
            if st.target > 0 { bv["target"] = st.target }          // アニメーションのデータには target を付けない (仕様)
            bvs.append(bv)
            var a: [String: Any] = ["bufferView": bvs.count - 1, "componentType": st.componentType,
                                    "count": st.count, "type": st.type]
            if let mm = st.minMax { a["min"] = mm.0.map { Double($0) }; a["max"] = mm.1.map { Double($0) } }
            accs.append(a)
            out.append(accs.count - 1)
        }
        setArray("bufferViews", bvs)
        setArray("accessors", accs)
        return out
    }

    static func floatBytes(_ v: [SIMD3<Float>]) -> Data {
        var d = Data(capacity: v.count * 12)
        for p in v { for c in [p.x, p.y, p.z] { var f = c.bitPattern.littleEndian; withUnsafeBytes(of: &f) { d.append(contentsOf: $0) } } }
        return d
    }
    private static func floatBytes2(_ v: [SIMD2<Float>]) -> Data {
        var d = Data(capacity: v.count * 8)
        for p in v { for c in [p.x, p.y] { var f = c.bitPattern.littleEndian; withUnsafeBytes(of: &f) { d.append(contentsOf: $0) } } }
        return d
    }
    static func minMax(_ v: [SIMD3<Float>]) -> ([Float], [Float]) {
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for p in v { lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p) }
        if v.isEmpty { lo = .zero; hi = .zero }
        return ([lo.x, lo.y, lo.z], [hi.x, hi.y, hi.z])
    }

    /// 生成した形を新しいメッシュとして追加し、メッシュ番号を返す
    func addMesh(name: String, data m: MeshData, material: Int?) -> Int {
        var idxBytes = Data(capacity: m.indices.count * 4)
        for i in m.indices { var x = i.littleEndian; withUnsafeBytes(of: &x) { idxBytes.append(contentsOf: $0) } }
        let acc = addStreams([
            Stream(bytes: GLTFDocument.floatBytes(m.positions), count: m.positions.count, type: "VEC3", comps: 3,
                   componentType: 5126, target: 34962, minMax: GLTFDocument.minMax(m.positions)),
            Stream(bytes: GLTFDocument.floatBytes(m.normals), count: m.normals.count, type: "VEC3", comps: 3,
                   componentType: 5126, target: 34962, minMax: nil),
            Stream(bytes: GLTFDocument.floatBytes2(m.uvs), count: m.uvs.count, type: "VEC2", comps: 2,
                   componentType: 5126, target: 34962, minMax: nil),
            Stream(bytes: idxBytes, count: m.indices.count, type: "SCALAR", comps: 1,
                   componentType: 5125, target: 34963, minMax: nil),
        ])
        var prim: [String: Any] = ["attributes": ["POSITION": acc[0], "NORMAL": acc[1], "TEXCOORD_0": acc[2]],
                                   "indices": acc[3], "mode": 4]
        if let mat = material { prim["material"] = mat }
        var ms = meshes
        ms.append(["name": name, "primitives": [prim]])
        setArray("meshes", ms)
        return ms.count - 1
    }

    /// ノードを追加 (parent が nil ならシーンの根に置く)。ノード番号を返す
    func addNode(name: String, mesh: Int?, translation: SIMD3<Double>, parent: Int?) -> Int {
        var ns = nodes
        var n: [String: Any] = ["name": name, "translation": [translation.x, translation.y, translation.z]]
        if let m = mesh { n["mesh"] = m }
        ns.append(n)
        setArray("nodes", ns)
        let idx = ns.count - 1
        if let p = parent, ns.indices.contains(p) {
            updateNode(p) { $0["children"] = (($0["children"] as? [Any]) ?? []) + [idx] }
        } else {
            var scenes = array("scenes")
            if scenes.isEmpty { scenes = [["nodes": [Int]()]]; json["scene"] = 0 }
            let si = min(max(GLTFDocument.int(json["scene"]) ?? 0, 0), scenes.count - 1)
            scenes[si]["nodes"] = ((scenes[si]["nodes"] as? [Any]) ?? []) + [idx]
            setArray("scenes", scenes)
        }
        return idx
    }

    /// このノードのメッシュが他のノードと共有されていれば、複製して専用にする (変形が他へ波及しないように)
    @discardableResult
    func makeMeshUnique(node i: Int) -> Int? {
        guard let mi = GLTFDocument.int(node(i)["mesh"]) else { return nil }
        let users = nodes.filter { GLTFDocument.int($0["mesh"]) == mi }.count
        if users <= 1 { return mi }
        var ms = meshes
        guard ms.indices.contains(mi) else { return mi }
        var copy = ms[mi]
        copy["name"] = ((copy["name"] as? String) ?? "mesh") + loc(" (変形用)")
        ms.append(copy)
        setArray("meshes", ms)
        updateNode(i) { $0["mesh"] = ms.count - 1 }
        return ms.count - 1
    }

    /// プリミティブの頂点位置と法線を新しいデータに差し替える (自由変形の適用)。
    /// 頂点の数・つながり (インデックス)・UV はそのまま。接線は合わなくなるので消す。
    func replacePrimitiveGeometry(mesh mi: Int, prim pi: Int, positions: [SIMD3<Float>], normals: [SIMD3<Float>]) {
        let acc = addStreams([
            Stream(bytes: GLTFDocument.floatBytes(positions), count: positions.count, type: "VEC3", comps: 3,
                   componentType: 5126, target: 34962, minMax: GLTFDocument.minMax(positions)),
            Stream(bytes: GLTFDocument.floatBytes(normals), count: normals.count, type: "VEC3", comps: 3,
                   componentType: 5126, target: 34962, minMax: nil),
        ])
        var ms = meshes
        guard ms.indices.contains(mi) else { return }
        var prims = GLTFDocument.dicts(ms[mi]["primitives"])
        guard prims.indices.contains(pi) else { return }
        var attrs = GLTFDocument.dict(prims[pi]["attributes"]) ?? [:]
        attrs["POSITION"] = acc[0]
        attrs["NORMAL"] = acc[1]
        attrs.removeValue(forKey: "TANGENT")
        prims[pi]["attributes"] = attrs
        prims[pi].removeValue(forKey: "targets")                  // モーフターゲットは形が合わなくなるので外す
        ms[mi]["primitives"] = prims
        setArray("meshes", ms)
    }

    // MARK: - 光源 (KHR_lights_punctual 拡張) とカメラ
    /// glTF の光源の一覧 (ルートの extensions.KHR_lights_punctual.lights)
    var lights: [[String: Any]] {
        GLTFDocument.dicts(GLTFDocument.dict(GLTFDocument.dict(json["extensions"])?["KHR_lights_punctual"])?["lights"])
    }
    func setLights(_ ls: [[String: Any]]) {
        var ext = GLTFDocument.dict(json["extensions"]) ?? [:]
        var lp = GLTFDocument.dict(ext["KHR_lights_punctual"]) ?? [:]
        lp["lights"] = ls
        ext["KHR_lights_punctual"] = lp
        json["extensions"] = ext
        addExtensionUsed("KHR_lights_punctual", required: false)
    }
    var cameras: [[String: Any]] { array("cameras") }

    /// ノードが持つ光源の番号
    func lightIndex(node i: Int) -> Int? {
        GLTFDocument.int(GLTFDocument.dict(GLTFDocument.dict(node(i)["extensions"])?["KHR_lights_punctual"])?["light"])
    }
    func cameraIndex(node i: Int) -> Int? { GLTFDocument.int(node(i)["camera"]) }

    func updateLight(_ li: Int, _ change: (inout [String: Any]) -> Void) {
        var ls = lights
        guard ls.indices.contains(li) else { return }
        change(&ls[li]); setLights(ls)
    }
    func updateCamera(_ ci: Int, _ change: (inout [String: Any]) -> Void) {
        var cs = cameras
        guard cs.indices.contains(ci) else { return }
        change(&cs[ci]); setArray("cameras", cs)
    }

    /// 「-Z 軸 (前) が forward を向く」回転 (glTF の光源・カメラは -Z 方向を向く)
    static func lookRotation(forward f: SIMD3<Double>, up: SIMD3<Double> = SIMD3(0, 1, 0)) -> simd_quatd {
        let z = -simd_normalize(f)
        var x = simd_cross(up, z)
        if simd_length(x) < 1e-6 { x = simd_cross(SIMD3(1, 0, 0), z) }      // 真上・真下を向く場合
        x = simd_normalize(x)
        let y = simd_cross(z, x)
        return simd_quatd(simd_double3x3(x, y, z)).normalized
    }

    /// 光源ノードを追加。type = "directional" / "point" / "spot"
    func addLight(type: String, position: SIMD3<Double>, forward: SIMD3<Double>, intensity: Double) -> Int {
        var ls = lights
        var l: [String: Any] = ["type": type, "color": [1.0, 1.0, 1.0], "intensity": intensity,
                                "name": type == "directional" ? loc("平行光源") : (type == "spot" ? loc("スポットライト") : loc("点光源"))]
        if type == "spot" { l["spot"] = ["innerConeAngle": 0.0, "outerConeAngle": Double.pi / 6] }
        ls.append(l)
        setLights(ls)
        let ni = addNode(name: l["name"] as? String ?? loc("光源"), mesh: nil, translation: position, parent: nil)
        updateNode(ni) { n in
            n["extensions"] = ["KHR_lights_punctual": ["light": ls.count - 1]]
            let q = GLTFDocument.lookRotation(forward: forward)
            n["rotation"] = [q.imag.x, q.imag.y, q.imag.z, q.real]
        }
        return ni
    }

    /// カメラ (視点) ノードを追加。eye から target を見る
    func addCamera(eye: SIMD3<Double>, target: SIMD3<Double>, yfovDegrees: Double) -> Int {
        var cs = cameras
        cs.append(["type": "perspective", "name": loc("カメラ \(cs.count + 1)"),
                   "perspective": ["yfov": yfovDegrees * .pi / 180, "znear": 0.01, "aspectRatio": 16.0 / 9.0]])
        setArray("cameras", cs)
        let ni = addNode(name: loc("カメラ \(cs.count)"), mesh: nil, translation: eye, parent: nil)
        updateNode(ni) { n in
            n["camera"] = cs.count - 1
            let q = GLTFDocument.lookRotation(forward: target - eye)
            n["rotation"] = [q.imag.x, q.imag.y, q.imag.z, q.real]
        }
        return ni
    }

    func addExtensionUsed(_ name: String, required: Bool) {
        var used = (json["extensionsUsed"] as? [String]) ?? []
        if !used.contains(name) { used.append(name); json["extensionsUsed"] = used }
        if required {
            var req = (json["extensionsRequired"] as? [String]) ?? []
            if !req.contains(name) { req.append(name); json["extensionsRequired"] = req }
        }
    }

    // MARK: - 保存
    /// すべての buffer と画像を 1 つのバイナリにまとめた JSON とバイナリを作る。
    /// excluding: 書き出さないノード (親から外す)。レンダリング用に非表示ノードを除くときに使う。
    func packed(excluding: Set<Int> = []) throws -> (json: [String: Any], bin: Data) {
        // JSON を深いコピー (元の文書を書き換えないため)
        let copyData = try JSONSerialization.data(withJSONObject: json)
        guard var out = try JSONSerialization.jsonObject(with: copyData) as? [String: Any] else {
            throw DocError.message(loc("JSON のコピーに失敗"))
        }
        var bin = Data()
        func align4() { while bin.count % 4 != 0 { bin.append(0) } }

        // 1) 既存の buffer を順に連結し、各 buffer の開始位置を記録
        var starts: [Int] = []
        let bufCount = GLTFDocument.dicts(out["buffers"]).count
        for i in 0..<bufCount {
            align4()
            starts.append(bin.count)
            if buffers.indices.contains(i) { bin.append(buffers[i]) }
        }
        // 2) bufferView の参照先を「まとめたバイナリの位置」に付け替え
        var bvs = GLTFDocument.dicts(out["bufferViews"])
        for k in bvs.indices {
            let b = GLTFDocument.int(bvs[k]["buffer"]) ?? 0
            let base = starts.indices.contains(b) ? starts[b] : 0
            bvs[k]["buffer"] = 0
            bvs[k]["byteOffset"] = base + (GLTFDocument.int(bvs[k]["byteOffset"]) ?? 0)
        }
        // 3) 外部ファイル (または data: URI) の画像もバイナリに埋め込む
        var imgs = GLTFDocument.dicts(out["images"])
        for k in imgs.indices {
            guard let uri = imgs[k]["uri"] as? String, let d = GLTFDocument.loadURI(uri, base: baseDir) else { continue }
            align4()
            bvs.append(["buffer": 0, "byteOffset": bin.count, "byteLength": d.count])
            bin.append(d)
            imgs[k].removeValue(forKey: "uri")
            imgs[k]["bufferView"] = bvs.count - 1
            if imgs[k]["mimeType"] == nil {
                let low = uri.lowercased()
                imgs[k]["mimeType"] = (low.hasSuffix(".jpg") || low.hasSuffix(".jpeg") || low.contains("image/jpeg"))
                    ? "image/jpeg" : (low.hasSuffix(".webp") ? "image/webp" : "image/png")
            }
        }
        align4()
        if !bvs.isEmpty { out["bufferViews"] = bvs }
        if !imgs.isEmpty { out["images"] = imgs }
        out["buffers"] = bin.isEmpty ? [] : [["byteLength": bin.count]]

        // 4) 除外ノードを親・シーンから外す
        if !excluding.isEmpty {
            var ns = GLTFDocument.dicts(out["nodes"])
            for k in ns.indices {
                if let ch = ns[k]["children"] as? [Any] {
                    let kept = ch.compactMap { GLTFDocument.int($0) }.filter { !excluding.contains($0) }
                    if kept.isEmpty { ns[k].removeValue(forKey: "children") } else { ns[k]["children"] = kept }
                }
            }
            out["nodes"] = ns
            var scenes = GLTFDocument.dicts(out["scenes"])
            for k in scenes.indices {
                if let rn = scenes[k]["nodes"] as? [Any] {
                    scenes[k]["nodes"] = rn.compactMap { GLTFDocument.int($0) }.filter { !excluding.contains($0) }
                }
            }
            out["scenes"] = scenes
        }
        var asset = GLTFDocument.dict(out["asset"]) ?? ["version": "2.0"]
        asset["generator"] = "RayTracer glTF Editor"
        out["asset"] = asset
        return (out, bin)
    }

    /// 保存。拡張子 .glb なら 1 ファイル、.gltf なら JSON + .bin
    func save(to url: URL, excluding: Set<Int> = []) throws {
        var (j, bin) = try packed(excluding: excluding)
        if url.pathExtension.lowercased() == "glb" {
            var jsonData = try JSONSerialization.data(withJSONObject: j, options: [.withoutEscapingSlashes])
            while jsonData.count % 4 != 0 { jsonData.append(0x20) }           // JSON は空白で 4 バイト境界に
            var binData = bin
            while binData.count % 4 != 0 { binData.append(0) }
            var file = Data()
            func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { file.append(contentsOf: $0) } }
            let total = 12 + 8 + jsonData.count + (binData.isEmpty ? 0 : 8 + binData.count)
            u32(0x4654_6C67); u32(2); u32(total)                               // ヘッダ: "glTF", 版 2, 全長
            u32(jsonData.count); u32(0x4E4F_534A); file.append(jsonData)       // JSON チャンク
            if !binData.isEmpty { u32(binData.count); u32(0x004E_4942); file.append(binData) }   // BIN チャンク
            try file.write(to: url)
        } else {
            let binName = url.deletingPathExtension().lastPathComponent + ".bin"
            if !bin.isEmpty {
                j["buffers"] = [["byteLength": bin.count, "uri": binName]]
                try bin.write(to: url.deletingLastPathComponent().appendingPathComponent(binName))
            }
            let data = try JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .withoutEscapingSlashes])
            try data.write(to: url)
        }
    }

    /// 保存後、以後はそのファイルを基準にする (相対パスの画像はすべて埋め込み済み)
    func adopt(savedURL url: URL) throws {
        let fresh = try GLTFDocument(url: url)
        json = fresh.json
        buffers = fresh.buffers
        sourceURL = url
        isUntitled = false
    }

    // MARK: - 統計
    var stats: [(String, String)] {
        var triangles = 0
        for i in 0..<meshes.count { triangles += triangleCount(mesh: i) }
        let asset = GLTFDocument.dict(json["asset"]) ?? [:]
        var rows: [(String, String)] = [
            (loc("ファイル"), sourceURL.lastPathComponent),
            (loc("glTF 版"), asset["version"] as? String ?? "?"),
            (loc("作成ツール"), asset["generator"] as? String ?? "-"),
            (loc("ノード"), "\(nodes.count)"),
            (loc("メッシュ"), "\(meshes.count)"),
            (loc("三角形"), "\(triangles)"),
            (loc("材質"), "\(materials.count)"),
            (loc("テクスチャ"), "\(array("textures").count)"),
            (loc("画像"), "\(array("images").count)"),
            (loc("アニメーション"), loc("\(array("animations").count) (保存時もそのまま残ります)")),
        ]
        if let ext = json["extensionsUsed"] as? [String], !ext.isEmpty { rows.append((loc("拡張機能"), ext.joined(separator: "\n"))) }
        if let c = asset["copyright"] as? String { rows.append((loc("著作権"), c)) }
        return rows
    }
}
