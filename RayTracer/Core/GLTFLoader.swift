import Foundation
import simd

// =====================================================================
// GLTFLoader.swift  — glTF 2.0 (.gltf / .glb) の読み込み
// ---------------------------------------------------------------------
// 【学習ポイント】glTF の構造 ("3D の JPEG" と呼ばれる標準形式)
//
//   scene ─ nodes (木構造。各ノードに 位置/回転/拡大 または 4x4 行列)
//              └ mesh ─ primitives (三角形の集まり + 材質番号)
//                          └ attributes: POSITION / NORMAL / TEXCOORD_0 / TANGENT
//                            indices   : 三角形の頂点番号
//   数値データは accessor → bufferView → buffer の 3 段階で指し示される:
//     buffer     … 生のバイト列 (.bin ファイル、GLB の BIN チャンク、data: URI)
//     bufferView … buffer の「どこからどこまで」(byteOffset, byteLength, byteStride)
//     accessor   … その範囲を「何型の何個の値」として読むか (componentType, type, count)
//
//   .gltf = JSON テキスト + 別ファイル (.bin, 画像)
//   .glb  = 1 ファイルにまとめたバイナリ:
//           [ヘッダ 12B: "glTF", 版, 全長] [JSON チャンク] [BIN チャンク]
//
//   ノードの行列は「親の行列 × 自分の行列」で掛け合わせて、最終的な位置 (ワールド座標) を求める。
//   法線は位置と違い「逆行列の転置」で変換する (拡大率が軸ごとに違うときに向きが狂わないように)。
// =====================================================================

enum GLTFLoader {

    struct Options {
        var fit: Double? = nil              // 最大幅をこの大きさにそろえる
        var anchorBottom = false            // true: 底面を y=0 に置く / false: 中心を原点に
        var maxTextureSize = 2048           // これより大きい画像は縮小 (メモリ節約)
        var overrideMaterial: Material? = nil   // 指定するとファイルの材質を使わない
        var hideNodes: [String] = []            // 名前にこれを含むノードは子ごと読み込まない
        var animationIndex: Int? = 0            // 再生する glTF アニメーションの番号 (nil = 動かさない)
        var animationSpeed = 1.0                // 再生の速さ (2 = 2 倍速)
        var loop = true                         // 最後まで行ったら最初から繰り返す

        /// 読み込み結果を使い回すための鍵 (同じファイル・同じ設定なら同じ鍵)
        var cacheKey: String {
            let o = overrideMaterial.map { "\(ObjectIdentifier($0).hashValue)" } ?? "-"
            return "\(fit ?? -1)|\(anchorBottom)|\(maxTextureSize)|\(o)|\(hideNodes.joined(separator: ","))|\(animationIndex ?? -1)"
        }
    }

    enum LoadError: Error { case message(String) }

    /// ファイルに入っている光源 (KHR_lights_punctual) とカメラ。位置は fit / anchor の後の座標
    struct Extras {
        struct Light {
            var type: String               // "directional" / "point" / "spot"
            var color: Vec3
            var intensity: Double
            var position: Vec3
            var direction: Vec3            // 光の進む向き (ノードの -Z)
            var outerConeDegrees: Double?
        }
        var lights: [Light] = []
        /// 最初のカメラ: 位置・向き (ノードの -Z)・縦の画角 (度)
        var camera: (position: Vec3, forward: Vec3, yfovDegrees: Double)?
        /// モデルの中心 (カメラの注視点を決めるのに使う)
        var modelCenter = Vec3.zero
    }

    /// 読み込み済みの glTF (ファイル名+設定ごと)。アニメーションの各フレームで解析・画像の展開をやり直さないため
    private static var assetCache: [String: GLTFAsset] = [:]
    private static let cacheLock = NSLock()

    /// glTF を読み込む (同じファイル・設定・更新日時なら前回の結果を使い回す)
    static func asset(url: URL, options: Options) throws -> GLTFAsset {
        let mod = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let key = url.standardizedFileURL.path + "|\(mod)|" + options.cacheKey
        cacheLock.lock()
        if let a = assetCache[key] { cacheLock.unlock(); return a }
        cacheLock.unlock()
        let a = try parse(url: url, options: options)
        cacheLock.lock()
        if assetCache.count > 16 { assetCache.removeAll() }       // 使いすぎ防止 (たまに全部捨てる)
        assetCache[key] = a
        cacheLock.unlock()
        return a
    }

    /// time 秒のポーズで三角形メッシュを作る (アニメーションが無いファイルは time を無視)
    static func load(url: URL, options: Options, time: Double = 0, extras: ((Extras) -> Void)? = nil) -> Hittable? {
        do {
            let start = Date()
            let a = try asset(url: url, options: options)
            var ex = Extras()
            let mesh = try a.instantiate(time: time, extras: &ex)
            extras?(ex)
            if time == 0 || !a.isAnimated {
                print(String(format: loc("🚗 glTF 読み込み: %@  三角形 %ld  (%.1f 秒)%@"),
                             url.lastPathComponent, mesh.triangleCount, Date().timeIntervalSince(start),
                             a.isAnimated ? String(format: loc("  アニメーション %.2f 秒"), a.duration) : ""))
            }
            return mesh
        } catch LoadError.message(let m) {
            print("⚠️ glTF: \(m)")
        } catch {
            print("⚠️ glTF: \(error.localizedDescription)")
        }
        return nil
    }

    // MARK: - JSON の値を取り出す小道具
    private static func int(_ a: Any?) -> Int? { (a as? NSNumber)?.intValue }
    private static func dbl(_ a: Any?) -> Double? { (a as? NSNumber)?.doubleValue }
    private static func dbls(_ a: Any?) -> [Double]? { (a as? [Any])?.compactMap { dbl($0) } }
    private static func dict(_ a: Any?) -> [String: Any]? { a as? [String: Any] }
    private static func dicts(_ a: Any?) -> [[String: Any]] { (a as? [Any])?.compactMap { $0 as? [String: Any] } ?? [] }

    // MARK: - 本体
    static func parse(url: URL, options: Options) throws -> GLTFAsset {
        let fileData = try Data(contentsOf: url)
        let baseDir = url.deletingLastPathComponent()

        // ---------- 1) .glb なら JSON と BIN に分ける ----------
        var jsonData = fileData
        var glbBin: Data? = nil
        if fileData.count >= 20 {
            let magic = fileData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
            if magic == 0x4654_6C67 {                               // "glTF" (リトルエンディアン)
                var off = 12
                var json: Data? = nil
                while off + 8 <= fileData.count {
                    let (len, type) = fileData.withUnsafeBytes {
                        ($0.loadUnaligned(fromByteOffset: off, as: UInt32.self),
                         $0.loadUnaligned(fromByteOffset: off + 4, as: UInt32.self))
                    }
                    let s = off + 8, e = min(fileData.count, s + Int(len))
                    if type == 0x4E4F_534A { json = fileData.subdata(in: s..<e) }      // "JSON"
                    if type == 0x004E_4942 { glbBin = fileData.subdata(in: s..<e) }    // "BIN\0"
                    off = e
                }
                guard let j = json else { throw LoadError.message(loc("GLB に JSON チャンクがありません")) }
                jsonData = j
            }
        }
        guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw LoadError.message(loc("JSON を読めません"))
        }

        // data: URI か、ファイルの相対パスを読む
        func loadURI(_ uri: String) -> Data? {
            if uri.hasPrefix("data:") {
                guard let r = uri.range(of: ";base64,") else { return nil }
                return Data(base64Encoded: String(uri[r.upperBound...]))
            }
            let path = uri.removingPercentEncoding ?? uri
            return try? Data(contentsOf: baseDir.appendingPathComponent(path))
        }

        // ---------- 2) buffer / bufferView / accessor ----------
        var buffers: [Data] = []
        for b in dicts(root["buffers"]) {
            if let uri = b["uri"] as? String {
                guard let d = loadURI(uri) else { throw LoadError.message(loc("バッファを読めません: \(uri)")) }
                buffers.append(d)
            } else {
                buffers.append(glbBin ?? Data())                    // GLB の BIN チャンク
            }
        }
        let bufferViews = dicts(root["bufferViews"])
        let accessors = dicts(root["accessors"])

        /// bufferView の中身 (Data, 開始位置, 刻み)
        func view(_ i: Int) -> (data: Data, offset: Int, stride: Int?)? {
            guard i >= 0, i < bufferViews.count else { return nil }
            let bv = bufferViews[i]
            let bi = int(bv["buffer"]) ?? 0
            guard bi >= 0, bi < buffers.count else { return nil }
            return (buffers[bi], int(bv["byteOffset"]) ?? 0, int(bv["byteStride"]))
        }

        /// accessor を Float の配列として読む (成分数 comps 個ずつ並ぶ)
        func readFloats(_ ai: Int) -> (values: [Float], comps: Int, count: Int)? {
            guard ai >= 0, ai < accessors.count else { return nil }
            let a = accessors[ai]
            guard let count = int(a["count"]), let ct = int(a["componentType"]),
                  let type = a["type"] as? String else { return nil }
            let comps: Int
            switch type {
            case "SCALAR": comps = 1
            case "VEC2": comps = 2
            case "VEC3": comps = 3
            case "VEC4": comps = 4
            default: return nil
            }
            let normalized = (a["normalized"] as? Bool) ?? false
            var out = [Float](repeating: 0, count: count * comps)
            guard let bvi = int(a["bufferView"]), let v = view(bvi) else { return (out, comps, count) }
            let size: Int
            switch ct {
            case 5120, 5121: size = 1
            case 5122, 5123: size = 2
            default: size = 4
            }
            let stride = v.stride ?? size * comps
            let base = v.offset + (int(a["byteOffset"]) ?? 0)
            v.data.withUnsafeBytes { raw in
                for i in 0..<count {
                    let rowStart = base + i * stride
                    if rowStart + size * comps > raw.count { break }
                    for c in 0..<comps {
                        let o = rowStart + c * size
                        var x: Float
                        switch ct {
                        case 5126: x = raw.loadUnaligned(fromByteOffset: o, as: Float.self)
                        case 5121:
                            let r = raw.loadUnaligned(fromByteOffset: o, as: UInt8.self)
                            x = normalized ? Float(r) / 255 : Float(r)
                        case 5120:
                            let r = raw.loadUnaligned(fromByteOffset: o, as: Int8.self)
                            x = normalized ? max(Float(r) / 127, -1) : Float(r)
                        case 5123:
                            let r = raw.loadUnaligned(fromByteOffset: o, as: UInt16.self)
                            x = normalized ? Float(r) / 65535 : Float(r)
                        case 5122:
                            let r = raw.loadUnaligned(fromByteOffset: o, as: Int16.self)
                            x = normalized ? max(Float(r) / 32767, -1) : Float(r)
                        case 5125:
                            x = Float(raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                        default: x = 0
                        }
                        out[i * comps + c] = x
                    }
                }
            }
            return (out, comps, count)
        }

        /// インデックス (頂点番号) を UInt32 の配列として読む
        func readIndices(_ ai: Int) -> [UInt32]? {
            guard ai >= 0, ai < accessors.count else { return nil }
            let a = accessors[ai]
            guard let count = int(a["count"]), let ct = int(a["componentType"]),
                  let bvi = int(a["bufferView"]), let v = view(bvi) else { return nil }
            let size = ct == 5121 ? 1 : (ct == 5123 ? 2 : 4)
            let stride = v.stride ?? size
            let base = v.offset + (int(a["byteOffset"]) ?? 0)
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

        // ---------- 3) 材質とテクスチャ ----------
        let materialsJ = dicts(root["materials"])
        let texturesJ = dicts(root["textures"])
        let imagesJ = dicts(root["images"])
        let samplersJ = dicts(root["samplers"])

        /// 材質が使う画像番号を先に集め、全コアで並列にデコードする (大きな PNG は 1 枚数百ミリ秒かかるため)
        func imageIndex(ofTexture ti: Int) -> Int? {
            guard ti >= 0, ti < texturesJ.count else { return nil }
            let t = texturesJ[ti]
            if let s = int(t["source"]) { return s }
            // WebP 拡張 (macOS は WebP を読める)
            if let ext = dict(t["extensions"]), let w = dict(ext["EXT_texture_webp"]), let s = int(w["source"]) { return s }
            return nil
        }
        var usedImages = Set<Int>()
        func collect(_ info: Any?) {
            if let d = dict(info), let ti = int(d["index"]), let ii = imageIndex(ofTexture: ti) { usedImages.insert(ii) }
        }
        if options.overrideMaterial == nil {
            for m in materialsJ {
                let pbr = dict(m["pbrMetallicRoughness"])
                collect(pbr?["baseColorTexture"]); collect(pbr?["metallicRoughnessTexture"])
                collect(m["normalTexture"]); collect(m["emissiveTexture"])
                if let ext = dict(m["extensions"]), let tr = dict(ext["KHR_materials_transmission"]) {
                    collect(tr["transmissionTexture"])
                }
            }
        }
        let imageList = Array(usedImages).filter { $0 >= 0 && $0 < imagesJ.count }
        var decoded = [Int: RGBATexture]()
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: imageList.count) { k in
            let ii = imageList[k]
            let img = imagesJ[ii]
            var data: Data? = nil
            if let uri = img["uri"] as? String {
                data = loadURI(uri)
            } else if let bvi = int(img["bufferView"]), bvi < bufferViews.count, let v = view(bvi) {
                let len = int(bufferViews[bvi]["byteLength"]) ?? 0
                if v.offset + len <= v.data.count { data = v.data.subdata(in: v.offset..<(v.offset + len)) }
            }
            guard let d = data, let tex = RGBATexture(data: d, maxSize: options.maxTextureSize) else {
                print(loc("⚠️ glTF: 画像を読めません (images[\(ii)])"))
                return
            }
            lock.lock(); decoded[ii] = tex; lock.unlock()
        }

        func wrapMode(_ gl: Int?) -> Int {
            switch gl { case 33071: return 1; case 33648: return 2; default: return 0 }   // CLAMP / MIRROR / REPEAT
        }

        /// textureInfo ({"index":…, "texCoord":…, "extensions":{KHR_texture_transform}}) → TextureRef
        func texRef(_ info: Any?) -> TextureRef? {
            guard let d = dict(info), let ti = int(d["index"]), let ii = imageIndex(ofTexture: ti),
                  let tex = decoded[ii] else { return nil }
            var r = TextureRef(texture: tex)
            if let si = int(texturesJ[ti]["sampler"]), si >= 0, si < samplersJ.count {
                r.wrapS = wrapMode(int(samplersJ[si]["wrapS"]))
                r.wrapT = wrapMode(int(samplersJ[si]["wrapT"]))
            }
            r.texCoord = int(d["texCoord"]) ?? 0
            if let ext = dict(d["extensions"]), let tt = dict(ext["KHR_texture_transform"]) {
                if let o = dbls(tt["offset"]), o.count == 2 { r.offset = SIMD2(o[0], o[1]) }
                if let s = dbls(tt["scale"]), s.count == 2 { r.scale = SIMD2(s[0], s[1]) }
                r.rotation = dbl(tt["rotation"]) ?? 0
                if let tc = int(tt["texCoord"]) { r.texCoord = tc }
            }
            return r
        }

        // 材質番号 0 は「材質の指定が無い面」用。glTF の materials[i] は i+1 番になる。
        var materials: [Material] = []
        var uvSetOfMaterial: [Int] = [0]           // 材質ごとに、どの TEXCOORD を使うか
        if let o = options.overrideMaterial {
            materials = [o]
        } else {
            let def = GLTFMaterial()
            def.name = "(default)"; def.metallic = 0; def.roughness = 0.8
            def.baseColor = SIMD4(0.7, 0.7, 0.7, 1)
            materials.append(def)
            for m in materialsJ {
                let g = GLTFMaterial()
                g.name = m["name"] as? String ?? ""
                let pbr = dict(m["pbrMetallicRoughness"]) ?? [:]
                if let c = dbls(pbr["baseColorFactor"]), c.count == 4 { g.baseColor = SIMD4(c[0], c[1], c[2], c[3]) }
                g.metallic = dbl(pbr["metallicFactor"]) ?? 1
                g.roughness = dbl(pbr["roughnessFactor"]) ?? 1
                g.baseTex = texRef(pbr["baseColorTexture"])
                g.mrTex = texRef(pbr["metallicRoughnessTexture"])
                g.normalTex = texRef(m["normalTexture"])
                g.normalScale = dbl(dict(m["normalTexture"])?["scale"]) ?? 1
                if let e = dbls(m["emissiveFactor"]), e.count == 3 { g.emissive = Vec3(e[0], e[1], e[2]) }
                g.emissiveTex = texRef(m["emissiveTexture"])
                switch m["alphaMode"] as? String {
                case "MASK": g.alphaMode = 1
                case "BLEND": g.alphaMode = 2
                default: g.alphaMode = 0
                }
                g.alphaCutoff = dbl(m["alphaCutoff"]) ?? 0.5
                if let ext = dict(m["extensions"]) {
                    if let t = dict(ext["KHR_materials_transmission"]) {
                        g.transmission = dbl(t["transmissionFactor"]) ?? 0
                        g.transmissionTex = texRef(t["transmissionTexture"])
                    }
                    if let i = dict(ext["KHR_materials_ior"]) { g.ior = dbl(i["ior"]) ?? 1.5 }
                    if let c = dict(ext["KHR_materials_clearcoat"]) {
                        g.clearcoat = dbl(c["clearcoatFactor"]) ?? 0
                        g.clearcoatRoughness = dbl(c["clearcoatRoughnessFactor"]) ?? 0
                    }
                    if let s = dict(ext["KHR_materials_emissive_strength"]) {
                        g.emissive = g.emissive * (dbl(s["emissiveStrength"]) ?? 1)
                    }
                }
                materials.append(g)
                uvSetOfMaterial.append(g.baseTex?.texCoord ?? g.normalTex?.texCoord ?? 0)
            }
        }

        // ---------- 4) ノード・メッシュ・カメラ・光源・アニメーションを取り出す ----------
        let nodesJ = dicts(root["nodes"])
        let meshesJ = dicts(root["meshes"])
        let camerasJ = dicts(root["cameras"])
        let lightsJ = dicts(dict(dict(root["extensions"])?["KHR_lights_punctual"])?["lights"])
        let scenes = dicts(root["scenes"])
        let asset = GLTFAsset()
        asset.materials = materials
        asset.fitTarget = options.fit
        asset.anchorBottom = options.anchorBottom
        asset.speed = options.animationSpeed
        asset.loop = options.loop
        let sceneIndex = int(root["scene"]) ?? 0
        if sceneIndex < scenes.count, let ns = scenes[sceneIndex]["nodes"] as? [Any] {
            asset.rootNodes = ns.compactMap { int($0) }
        } else {
            // scene が無い場合: 誰の子でもないノードを根とする
            var isChild = Set<Int>()
            for n in nodesJ { for c in (n["children"] as? [Any] ?? []) { if let i = int(c) { isChild.insert(i) } } }
            asset.rootNodes = (0..<nodesJ.count).filter { !isChild.contains($0) }
        }

        for n in nodesJ {
            var info = GLTFAsset.Node()
            info.name = n["name"] as? String ?? ""
            info.children = (n["children"] as? [Any] ?? []).compactMap { int($0) }
            if let m = dbls(n["matrix"]), m.count == 16 {                       // 列優先で 16 個
                info.matrix = simd_double4x4(columns: (SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                                                       SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15])))
            }
            if let t = dbls(n["translation"]), t.count == 3 { info.t = SIMD3(t[0], t[1], t[2]) }
            if let q = dbls(n["rotation"]), q.count == 4 { info.r = simd_quatd(ix: q[0], iy: q[1], iz: q[2], r: q[3]).normalized }
            if let sc = dbls(n["scale"]), sc.count == 3 { info.s = SIMD3(sc[0], sc[1], sc[2]) }
            info.mesh = int(n["mesh"]).flatMap { $0 >= 0 && $0 < meshesJ.count ? $0 : nil }
            if let ci = int(n["camera"]), ci >= 0, ci < camerasJ.count {
                info.cameraYFov = (dbl(dict(camerasJ[ci]["perspective"])?["yfov"]) ?? 0.8) * 180 / .pi
            }
            if let ext = dict(n["extensions"]), let lp = dict(ext["KHR_lights_punctual"]),
               let li = int(lp["light"]), li >= 0, li < lightsJ.count {
                let l = lightsJ[li]
                let c = dbls(l["color"]) ?? [1, 1, 1]
                let outer = dbl(dict(l["spot"])?["outerConeAngle"]) ?? (.pi / 4)
                info.light = Extras.Light(type: l["type"] as? String ?? "point",
                                          color: c.count >= 3 ? Vec3(c[0], c[1], c[2]) : Vec3(1, 1, 1),
                                          intensity: dbl(l["intensity"]) ?? 1, position: .zero, direction: Vec3(0, 0, -1),
                                          outerConeDegrees: outer * 180 / .pi)
            }
            if !options.hideNodes.isEmpty {
                let name = info.name.lowercased()
                info.hidden = options.hideNodes.contains { !$0.isEmpty && name.contains($0.lowercased()) }
            }
            asset.nodes.append(info)
        }

        // メッシュの三角形 (メッシュ自身の座標のまま。ノードの行列は instantiate で掛ける)
        var skipped = 0
        for mj in meshesJ {
            var prims: [GLTFAsset.Primitive] = []
            for prim in dicts(mj["primitives"]) {
                let mode = int(prim["mode"]) ?? 4
                guard mode == 4 || mode == 5 || mode == 6 else { skipped += 1; continue }   // 三角形以外 (線・点) は無視
                guard let attrs = dict(prim["attributes"]), let pa = int(attrs["POSITION"]),
                      let pos = readFloats(pa), pos.comps == 3, pos.count > 0 else { continue }
                let vcount = pos.count
                let gmat = int(prim["material"]) ?? -1
                let matIndex = options.overrideMaterial != nil ? 0 : ((gmat >= 0 && gmat + 1 < materials.count) ? gmat + 1 : 0)
                let uvSet = matIndex < uvSetOfMaterial.count ? uvSetOfMaterial[matIndex] : 0
                let nrm = int(attrs["NORMAL"]).flatMap { readFloats($0) }
                let tex = (int(attrs["TEXCOORD_\(uvSet)"]) ?? int(attrs["TEXCOORD_0"])).flatMap { readFloats($0) }
                let tng = int(attrs["TANGENT"]).flatMap { readFloats($0) }

                // 三角形リストにそろえる (strip / fan を変換)
                var ind: [UInt32] = int(prim["indices"]).flatMap { readIndices($0) } ?? (0..<UInt32(vcount)).map { $0 }
                if mode == 5 {          // TRIANGLE_STRIP
                    var l: [UInt32] = []
                    if ind.count >= 3 {
                        for i in 0..<(ind.count - 2) {
                            if i % 2 == 0 { l += [ind[i], ind[i + 1], ind[i + 2]] } else { l += [ind[i + 1], ind[i], ind[i + 2]] }
                        }
                    }
                    ind = l
                } else if mode == 6 {   // TRIANGLE_FAN
                    var l: [UInt32] = []
                    if ind.count >= 3 { for i in 1..<(ind.count - 1) { l += [ind[0], ind[i], ind[i + 1]] } }
                    ind = l
                }
                var p = GLTFAsset.Primitive()
                p.material = UInt16(min(matIndex, Int(UInt16.max)))
                p.positions = (0..<vcount).map { SIMD3<Float>(pos.values[3 * $0], pos.values[3 * $0 + 1], pos.values[3 * $0 + 2]) }
                p.uvs = (0..<vcount).map { v in
                    if let t = tex, t.comps == 2, v < t.count { return SIMD2<Float>(t.values[2 * v], t.values[2 * v + 1]) }
                    return SIMD2<Float>(0, 0)
                }
                if let tg = tng, tg.comps == 4 {
                    p.tangents = (0..<vcount).map { v in
                        v < tg.count ? SIMD4<Float>(tg.values[4 * v], tg.values[4 * v + 1], tg.values[4 * v + 2], tg.values[4 * v + 3])
                                     : SIMD4<Float>(0, 0, 0, 0)
                    }
                }
                // 範囲外の番号は捨てる
                var t = 0
                while t + 2 < ind.count {
                    let a = ind[t], b = ind[t + 1], c = ind[t + 2]
                    t += 3
                    if Int(a) >= vcount || Int(b) >= vcount || Int(c) >= vcount { continue }
                    p.indices += [a, b, c]
                }
                // 法線: ファイルにあればそれ、無い頂点は周りの面の向きの平均 (メッシュの座標で計算)
                var N = [SIMD3<Float>](repeating: .zero, count: vcount)
                if let nr = nrm, nr.comps == 3 {
                    for v in 0..<min(vcount, nr.count) { N[v] = SIMD3<Float>(nr.values[3 * v], nr.values[3 * v + 1], nr.values[3 * v + 2]) }
                }
                if N.contains(where: { $0 == .zero }) {
                    var acc = [SIMD3<Float>](repeating: .zero, count: vcount)
                    var k = 0
                    while k + 2 < p.indices.count {
                        let a = Int(p.indices[k]), b = Int(p.indices[k + 1]), c = Int(p.indices[k + 2])
                        let f = simd_cross(p.positions[b] - p.positions[a], p.positions[c] - p.positions[a])
                        acc[a] += f; acc[b] += f; acc[c] += f
                        k += 3
                    }
                    for i in 0..<vcount where N[i] == .zero {
                        let l = simd_length(acc[i])
                        N[i] = l > 0 ? acc[i] / l : SIMD3<Float>(0, 1, 0)
                    }
                }
                p.normals = N
                prims.append(p)
            }
            asset.meshes.append(prims)
        }
        if skipped > 0 { print(loc("ℹ️ glTF: 三角形以外のプリミティブ \(skipped) 個を省略")) }

        // アニメーション (sampler の時刻と値を読んでおく)
        let animsJ = dicts(root["animations"])
        asset.animationNames = animsJ.enumerated().map { ($0.element["name"] as? String) ?? "Animation \($0.offset)" }
        if let ai = options.animationIndex, ai >= 0, ai < animsJ.count {
            let a = animsJ[ai]
            let samplers = dicts(a["samplers"])
            for ch in dicts(a["channels"]) {
                guard let si = int(ch["sampler"]), si >= 0, si < samplers.count,
                      let tg = dict(ch["target"]), let node = int(tg["node"]), node >= 0, node < asset.nodes.count,
                      let path = tg["path"] as? String, ["translation", "rotation", "scale"].contains(path),
                      let inp = int(samplers[si]["input"]), let out = int(samplers[si]["output"]),
                      let times = readFloats(inp), let vals = readFloats(out) else { continue }
                let comps = path == "rotation" ? 4 : 3
                guard vals.comps == comps, times.count > 0 else { continue }
                var c = GLTFAsset.Channel()
                c.node = node
                c.path = path == "translation" ? 0 : (path == "rotation" ? 1 : 2)
                c.times = times.values
                c.values = vals.values
                switch samplers[si]["interpolation"] as? String {
                case "STEP": c.mode = 1
                case "CUBICSPLINE": c.mode = 2
                default: c.mode = 0
                }
                let need = times.count * comps * (c.mode == 2 ? 3 : 1)
                guard c.values.count >= need else { continue }
                asset.channels.append(c)
                asset.duration = max(asset.duration, Double(times.values.last ?? 0))
            }
        }
        guard asset.meshes.contains(where: { !$0.isEmpty }) else { throw LoadError.message(loc("三角形がありません")) }

        // 大きさ合わせ (fit) は 0 秒のポーズで決め、全フレームで同じ値を使う (途中で大きさが変わらないように)
        try asset.computeFit()
        let mats = materials.compactMap { ($0 as? GLTFMaterial)?.name }.joined(separator: ", ")
        if !mats.isEmpty { print(loc("   材質: \(mats)")) }
        return asset
    }
}

// MARK: - 読み込んだ glTF (時刻を指定してメッシュにできる)
final class GLTFAsset {
    struct Node {
        var name = ""
        var children: [Int] = []
        var matrix: simd_double4x4? = nil
        var t = SIMD3<Double>(0, 0, 0)
        var r = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var s = SIMD3<Double>(1, 1, 1)
        var mesh: Int? = nil
        var cameraYFov: Double? = nil
        var light: GLTFLoader.Extras.Light? = nil
        var hidden = false
    }
    struct Primitive {
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var tangents: [SIMD4<Float>]? = nil
        var indices: [UInt32] = []
        var material: UInt16 = 0
    }
    /// アニメーションの 1 本の線: ノード node の path (0=位置, 1=回転, 2=拡大) を times / values で動かす
    struct Channel {
        var node = 0
        var path = 0
        var mode = 0            // 0 = LINEAR, 1 = STEP, 2 = CUBICSPLINE
        var times: [Float] = []
        var values: [Float] = []
    }

    var nodes: [Node] = []
    var rootNodes: [Int] = []
    var meshes: [[Primitive]] = []
    var materials: [Material] = []
    var channels: [Channel] = []
    var animationNames: [String] = []
    var duration: Double = 0
    var speed = 1.0
    var loop = true
    var fitTarget: Double? = nil
    var anchorBottom = false
    private var fitCenter = SIMD3<Double>(0, 0, 0)
    private var fitScale = 1.0

    var isAnimated: Bool { !channels.isEmpty && duration > 0 }

    /// 動きが「形のあるノード」に及ぶか (親が動けば子も動く)。false なら形は 0 秒のまま使い回せる
    var meshAnimated: Bool { animatedSubtreeHas { $0.mesh != nil } }
    /// 動きがカメラに及ぶか (カメラだけ動く glTF もある)
    var cameraAnimated: Bool { animatedSubtreeHas { $0.cameraYFov != nil } }

    private func animatedSubtreeHas(_ test: (Node) -> Bool) -> Bool {
        guard isAnimated else { return false }
        let moving = Set(channels.map { $0.node })
        var stack: [(Int, Bool)] = rootNodes.map { ($0, false) }
        var visited = 0
        while let item = stack.popLast() {
            visited += 1
            let i = item.0
            if visited > 100_000 || i < 0 || i >= nodes.count { continue }
            let n = nodes[i]
            if n.hidden { continue }
            let m = item.1 || moving.contains(i)
            if m && test(n) { return true }
            for c in n.children { stack.append((c, m)) }
        }
        return false
    }

    /// 時刻 time (シーンの時刻) の最初のカメラの位置・向き・画角 (fit 後の座標)。形は作らないので速い
    func cameraPose(at time: Double) -> (position: Vec3, forward: Vec3, yfovDegrees: Double)? {
        let F = fitMatrix
        var out: (position: Vec3, forward: Vec3, yfovDegrees: Double)? = nil
        traverse(at: time) { w, node in
            guard out == nil, let yfov = node.cameraYFov else { return }
            let world = F * w
            var fwd = -Vec3(world.columns.2.x, world.columns.2.y, world.columns.2.z)
            fwd = fwd.lengthSquared > 1e-18 ? fwd.normalized : Vec3(0, 0, -1)
            out = (Vec3(world.columns.3.x, world.columns.3.y, world.columns.3.z), fwd, yfov)
        }
        return out
    }

    /// fit (中心を原点へ動かして fitScale 倍) の行列
    private var fitMatrix: simd_double4x4 {
        guard fitTarget != nil else { return matrix_identity_double4x4 }
        var F = simd_double4x4(diagonal: SIMD4(fitScale, fitScale, fitScale, 1))
        F.columns.3 = SIMD4(-fitCenter.x * fitScale, -fitCenter.y * fitScale, -fitCenter.z * fitScale, 1)
        return F
    }

    /// シーンの時刻 → glTF の時刻 (速さ・繰り返しを反映)
    func clipTime(_ time: Double) -> Double {
        guard duration > 0 else { return 0 }
        let t = time * speed
        if loop { let r = t.truncatingRemainder(dividingBy: duration); return r < 0 ? r + duration : r }
        return min(max(t, 0), duration)
    }

    /// 1 本の線の時刻 t の値
    private func sample(_ c: Channel, _ t: Float) -> [Double] {
        let comps = c.path == 1 ? 4 : 3
        let n = c.times.count
        func value(_ k: Int) -> [Double] {
            let e = c.mode == 2 ? 3 * k + 1 : k                 // CUBICSPLINE は (入り接線, 値, 出接線)
            return (0..<comps).map { Double(c.values[e * comps + $0]) }
        }
        if n == 1 || t <= c.times[0] { return value(0) }
        if t >= c.times[n - 1] { return value(n - 1) }
        var lo = 0, hi = n - 1                                   // 二分探索で区間を探す
        while hi - lo > 1 { let m = (lo + hi) / 2; if c.times[m] <= t { lo = m } else { hi = m } }
        let t0 = c.times[lo], t1 = c.times[hi]
        let dt = Double(t1 - t0)
        let a = Double((t - t0) / max(t1 - t0, 1e-9))
        let v0 = value(lo), v1 = value(hi)
        var out: [Double]
        switch c.mode {
        case 1:
            return v0
        case 2:
            // エルミート曲線: 値と接線から滑らかな曲線を作る
            func tan(_ k: Int, _ which: Int) -> [Double] {    // which: 0 = 入り, 2 = 出
                (0..<comps).map { Double(c.values[(3 * k + which) * comps + $0]) }
            }
            let b0 = tan(lo, 2), a1 = tan(hi, 0)
            let a2 = a * a, a3 = a2 * a
            out = (0..<comps).map { i in
                (2 * a3 - 3 * a2 + 1) * v0[i] + (a3 - 2 * a2 + a) * dt * b0[i]
                    + (-2 * a3 + 3 * a2) * v1[i] + (a3 - a2) * dt * a1[i]
            }
        default:
            if c.path == 1 {
                let q0 = simd_quatd(ix: v0[0], iy: v0[1], iz: v0[2], r: v0[3])
                var q1 = simd_quatd(ix: v1[0], iy: v1[1], iz: v1[2], r: v1[3])
                if simd_dot(q0.vector, q1.vector) < 0 { q1 = simd_quatd(vector: -q1.vector) }
                let q = simd_slerp(q0, q1, a)
                return [q.imag.x, q.imag.y, q.imag.z, q.real]
            }
            out = zip(v0, v1).map { $0 + ($1 - $0) * a }
        }
        if c.path == 1 {
            let l = sqrt(out.reduce(0) { $0 + $1 * $1 })
            if l > 1e-12 { out = out.map { $0 / l } }
        }
        return out
    }

    /// 時刻 t (glTF の時刻) の各ノードの行列 (自分だけ)
    private func localMatrices(at t: Double) -> [simd_double4x4] {
        var trs = nodes.map { ($0.t, $0.r, $0.s) }
        let tf = Float(t)
        for c in channels {
            let v = sample(c, tf)
            switch c.path {
            case 0: trs[c.node].0 = SIMD3(v[0], v[1], v[2])
            case 1: trs[c.node].1 = simd_quatd(ix: v[0], iy: v[1], iz: v[2], r: v[3]).normalized
            default: trs[c.node].2 = SIMD3(v[0], v[1], v[2])
            }
        }
        let animated = Set(channels.map { $0.node })
        return nodes.indices.map { i in
            if let m = nodes[i].matrix, !animated.contains(i) { return m }
            var T = matrix_identity_double4x4
            T.columns.3 = SIMD4(trs[i].0.x, trs[i].0.y, trs[i].0.z, 1)
            let R = simd_double4x4(trs[i].1)
            let S = simd_double4x4(diagonal: SIMD4(trs[i].2.x, trs[i].2.y, trs[i].2.z, 1))
            return T * R * S
        }
    }

    /// 0 秒のポーズで、fit (最大幅) と anchor (中心 / 底面) を決める
    func computeFit() throws {
        fitCenter = .zero; fitScale = 1
        guard let target = fitTarget, target > 0 else { return }
        var lo = SIMD3<Double>(repeating: .infinity), hi = SIMD3<Double>(repeating: -.infinity)
        traverse(at: 0) { world, node in
            guard let mi = node.mesh else { return }
            for p in self.meshes[mi] {
                for v in p.positions {
                    let q = world * SIMD4<Double>(Double(v.x), Double(v.y), Double(v.z), 1)
                    lo = simd_min(lo, SIMD3(q.x, q.y, q.z)); hi = simd_max(hi, SIMD3(q.x, q.y, q.z))
                }
            }
        }
        guard lo.x <= hi.x else { throw GLTFLoader.LoadError.message(loc("三角形がありません")) }
        let ext = hi - lo
        fitScale = target / max(ext.x, max(ext.y, max(ext.z, 1e-12)))
        fitCenter = (lo + hi) * 0.5
        if anchorBottom { fitCenter.y = lo.y }
    }

    /// ノードの木を順にたどる (world = そのノードのワールド行列)
    private func traverse(at time: Double, _ visit: (simd_double4x4, Node) -> Void) {
        let locals = localMatrices(at: clipTime(time))
        var stack: [(Int, simd_double4x4)] = rootNodes.map { ($0, matrix_identity_double4x4) }
        var visited = 0
        while let item = stack.popLast() {
            let ni = item.0, parent = item.1
            visited += 1
            if visited > 100_000 || ni < 0 || ni >= nodes.count { continue }    // 壊れたファイル対策
            let node = nodes[ni]
            if node.hidden { continue }                                      // 非表示指定 (子も含めて飛ばす)
            let world = parent * locals[ni]
            for c in node.children { stack.append((c, world)) }
            visit(world, node)
        }
    }

    /// time 秒 (シーンの時刻) のポーズの三角形メッシュ
    func instantiate(time: Double, extras: inout GLTFLoader.Extras) throws -> TriangleMesh {
        // fit: 中心を原点へ動かして fitScale 倍する行列
        let F = fitMatrix
        var P: [SIMD3<Float>] = [], N: [SIMD3<Float>] = [], UV: [SIMD2<Float>] = [], TG: [SIMD4<Float>] = []
        var I: [UInt32] = [], M: [UInt16] = []
        let anyTangent = meshes.contains { $0.contains { $0.tangents != nil } }
        var ex = GLTFLoader.Extras()

        traverse(at: time) { w, node in
            let world = F * w
            // カメラ・光源を持つノード: 位置と向き (-Z 軸) を記録 (glTF も SceneKit も -Z が前)
            let wpos = Vec3(world.columns.3.x, world.columns.3.y, world.columns.3.z)
            var fwd = -Vec3(world.columns.2.x, world.columns.2.y, world.columns.2.z)
            fwd = fwd.lengthSquared > 1e-18 ? fwd.normalized : Vec3(0, 0, -1)
            if ex.camera == nil, let yfov = node.cameraYFov { ex.camera = (wpos, fwd, yfov) }
            if var l = node.light {
                l.position = wpos; l.direction = fwd
                if fitTarget != nil && l.type != "directional" { l.intensity *= fitScale * fitScale }   // 距離の 2 乗で弱まる分
                ex.lights.append(l)
            }
            guard let mi = node.mesh else { return }

            // 法線用の行列 (左上 3x3 の逆行列の転置)。裏返し (行列式が負) なら三角形の向きも反転
            let m3 = simd_double3x3(SIMD3(world.columns.0.x, world.columns.0.y, world.columns.0.z),
                                    SIMD3(world.columns.1.x, world.columns.1.y, world.columns.1.z),
                                    SIMD3(world.columns.2.x, world.columns.2.y, world.columns.2.z))
            let det = m3.determinant
            let nMat = abs(det) > 1e-20 ? m3.inverse.transpose : m3
            let flip = det < 0
            let wf = SceneBaker.floatMatrix(world)
            let nf = simd_float3x3(SIMD3<Float>(Float(nMat.columns.0.x), Float(nMat.columns.0.y), Float(nMat.columns.0.z)),
                                   SIMD3<Float>(Float(nMat.columns.1.x), Float(nMat.columns.1.y), Float(nMat.columns.1.z)),
                                   SIMD3<Float>(Float(nMat.columns.2.x), Float(nMat.columns.2.y), Float(nMat.columns.2.z)))
            let mf = simd_float3x3(SIMD3<Float>(Float(m3.columns.0.x), Float(m3.columns.0.y), Float(m3.columns.0.z)),
                                   SIMD3<Float>(Float(m3.columns.1.x), Float(m3.columns.1.y), Float(m3.columns.1.z)),
                                   SIMD3<Float>(Float(m3.columns.2.x), Float(m3.columns.2.y), Float(m3.columns.2.z)))
            for p in meshes[mi] {
                let base = UInt32(P.count)
                for v in p.positions { let q = wf * SIMD4<Float>(v.x, v.y, v.z, 1); P.append(SIMD3(q.x, q.y, q.z)) }
                for n in p.normals {
                    let q = nf * n, l = simd_length(q)
                    N.append(l > 1e-12 ? q / l : SIMD3<Float>(0, 1, 0))
                }
                UV += p.uvs
                if let tg = p.tangents {
                    for t in tg {
                        let t3 = mf * SIMD3<Float>(t.x, t.y, t.z)
                        TG.append(SIMD4<Float>(t3.x, t3.y, t3.z, t.w * (flip ? -1 : 1)))
                    }
                } else if anyTangent {
                    TG += [SIMD4<Float>](repeating: .zero, count: p.positions.count)   // 長さ 0 = UV から計算する印
                }
                var k = 0
                while k + 2 < p.indices.count {
                    let a = p.indices[k], b = p.indices[k + 1], c = p.indices[k + 2]
                    if flip { I += [base + a, base + c, base + b] } else { I += [base + a, base + b, base + c] }
                    M.append(p.material)
                    k += 3
                }
            }
        }
        guard !I.isEmpty else { throw GLTFLoader.LoadError.message(loc("三角形がありません")) }
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for p in P { lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p) }
        let m = (lo + hi) * 0.5
        ex.modelCenter = Vec3(Double(m.x), Double(m.y), Double(m.z))
        extras = ex
        return TriangleMesh(positions: P, normals: N, uvs: UV, tangents: anyTangent ? TG : [],
                            indices: I, triangleMaterials: M, materials: materials)
    }
}
