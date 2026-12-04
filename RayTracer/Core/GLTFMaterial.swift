import Foundation
import ImageIO
import CoreGraphics
import simd

// =====================================================================
// GLTFMaterial.swift  — glTF の PBR 材質とテクスチャ
// ---------------------------------------------------------------------
// 【学習ポイント】PBR (物理ベースレンダリング) の Metallic-Roughness モデル
//   glTF の材質は、次の少数のパラメータで「実在の物の見え方」を表します。
//     baseColor  … 地の色 (金属なら反射の色)
//     metallic   … 0 = 非金属 (プラスチック・木など) / 1 = 金属
//     roughness  … 0 = つるつる (くっきり映り込む) / 1 = ざらざら (ぼやける)
//     normal     … 細かな凹凸を「法線の向き」だけで表す画像 (法線マップ)
//     emissive   … 自ら光る色 (ランプなど)
//   拡張機能:
//     KHR_materials_transmission … ガラスのように光が透過する割合
//     KHR_materials_ior          … 屈折率 (ガラス 1.5)
//     KHR_materials_clearcoat    … 塗装の上のクリア層 (車のボディ)
//     KHR_materials_emissive_strength … 発光の強さ
//     KHR_texture_transform      … テクスチャの移動・回転・拡大
//
//   テクスチャは 1 画素 4 バイト (RGBA) のまま保持し、使うときに 0〜1 に直します。
//   (Double 3つで持つと 1 画素 24 バイトになり、4K 画像 1 枚で 400MB にもなるため)
// =====================================================================

// MARK: - RGBA8 テクスチャ
final class RGBATexture {
    let width: Int
    let height: Int
    let px: [UInt8]           // RGBA の順。1 行目が画像の「上」
    /// 透明な画素を含むか
    let hasAlpha: Bool

    /// sRGB (画像の色) → リニア (計算用の明るさ) の変換表
    static let srgbToLinear: [Double] = (0..<256).map { i in
        let c = Double(i) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// PNG / JPEG / WebP などのデータから作る。maxSize より大きい画像は縮小する。
    init?(data: Data, maxSize: Int) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        var w = img.width, h = img.height
        let longest = max(w, h)
        if maxSize > 0 && longest > maxSize {
            let s = Double(maxSize) / Double(longest)
            w = max(1, Int(Double(w) * s)); h = max(1, Int(Double(h) * s))
        }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok: Bool = bytes.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        // CGContext は「色 × 透明度」で保存するので、透明度で割って元の色に戻す
        var anyAlpha = false
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let a = bytes[i + 3]
            if a < 255 {
                if a < 250 { anyAlpha = true }
                if a > 0 {
                    for c in 0..<3 { bytes[i + c] = UInt8(min(255, Int(bytes[i + c]) * 255 / Int(a))) }
                }
            }
        }
        width = w; height = h; px = bytes; hasAlpha = anyAlpha
    }

    /// バイリニア補間で 1 点を読む (0〜1 の RGBA、色空間の変換はしない)
    /// wrap: 0 = 繰り返し, 1 = 端で止める, 2 = 鏡写し
    func sample(_ u: Double, _ v: Double, wrapS: Int = 0, wrapT: Int = 0) -> SIMD4<Double> {
        let x = u * Double(width) - 0.5, y = v * Double(height) - 0.5
        let x0 = x.rounded(.down), y0 = y.rounded(.down)
        let fx = x - x0, fy = y - y0
        let ix = Int(x0), iy = Int(y0)
        @inline(__always) func wrap(_ i: Int, _ n: Int, _ mode: Int) -> Int {
            switch mode {
            case 1: return min(max(i, 0), n - 1)
            case 2:
                let p = ((i % (2 * n)) + 2 * n) % (2 * n)
                return p < n ? p : 2 * n - 1 - p
            default: return ((i % n) + n) % n
            }
        }
        @inline(__always) func texel(_ i: Int, _ j: Int) -> SIMD4<Double> {
            let o = (wrap(j, height, wrapT) * width + wrap(i, width, wrapS)) * 4
            return SIMD4<Double>(Double(px[o]), Double(px[o + 1]), Double(px[o + 2]), Double(px[o + 3]))
        }
        let a = texel(ix, iy), b = texel(ix + 1, iy), c = texel(ix, iy + 1), d = texel(ix + 1, iy + 1)
        let top = a + (b - a) * fx
        let bottom = c + (d - c) * fx
        return (top + (bottom - top) * fy) / 255
    }
}

// MARK: - テクスチャの参照 (どの画像を、どの変換で使うか)
struct TextureRef {
    let texture: RGBATexture
    var wrapS = 0, wrapT = 0
    var texCoord = 0                         // 使う UV の番号 (TEXCOORD_n)
    // KHR_texture_transform
    var offset = SIMD2<Double>(0, 0)
    var scale = SIMD2<Double>(1, 1)
    var rotation = 0.0

    func sample(_ u: Double, _ v: Double) -> SIMD4<Double> {
        var uv = SIMD2<Double>(u, v)
        if rotation != 0 || scale != SIMD2(1, 1) || offset != SIMD2(0, 0) {
            // 拡大 → 回転 → 移動 の順 (glTF の仕様どおり)
            let su = uv.x * scale.x, sv = uv.y * scale.y
            let c = cos(rotation), s = sin(rotation)
            uv = SIMD2(c * su + s * sv + offset.x, -s * su + c * sv + offset.y)
        }
        return texture.sample(uv.x, uv.y, wrapS: wrapS, wrapT: wrapT)
    }

    /// 色として読む (sRGB → リニアに変換)。透明度はそのまま。
    func sampleColor(_ u: Double, _ v: Double) -> SIMD4<Double> {
        let t = sample(u, v)
        func lin(_ x: Double) -> Double {
            let i = Int((min(max(x, 0), 1) * 255).rounded())
            return RGBATexture.srgbToLinear[i]
        }
        return SIMD4<Double>(lin(t.x), lin(t.y), lin(t.z), t.w)
    }
}

// MARK: - glTF 材質
final class GLTFMaterial: Material, SurfaceDetail {
    var name = ""
    var baseColor = SIMD4<Double>(1, 1, 1, 1)       // リニア RGBA
    var baseTex: TextureRef?
    var metallic = 1.0                              // glTF の既定値は 1
    var roughness = 1.0
    var mrTex: TextureRef?                          // G = roughness, B = metallic
    var normalTex: TextureRef?
    var normalScale = 1.0
    var emissive = Vec3.zero
    var emissiveTex: TextureRef?
    var transmission = 0.0
    var transmissionTex: TextureRef?                // R = 透過率
    var ior = 1.5
    var clearcoat = 0.0
    var clearcoatRoughness = 0.0
    var alphaMode = 0                               // 0 = OPAQUE, 1 = MASK, 2 = BLEND
    var alphaCutoff = 0.5

    // ---------- テクスチャ込みの値を取り出す ----------
    func baseRGBA(_ u: Double, _ v: Double) -> SIMD4<Double> {
        guard let t = baseTex else { return baseColor }
        return baseColor * t.sampleColor(u, v)
    }

    func metallicRoughness(_ u: Double, _ v: Double) -> (metal: Double, rough: Double) {
        guard let t = mrTex else { return (metallic, roughness) }
        let s = t.sample(u, v)
        return (metallic * s.z, roughness * s.y)
    }

    func transmissionAt(_ u: Double, _ v: Double) -> Double {
        guard transmission > 0 else { return 0 }
        guard let t = transmissionTex else { return transmission }
        return transmission * t.sample(u, v).x
    }

    // ---------- Material プロトコル ----------
    func albedo(u: Double, v: Double, point: Vec3) -> Vec3 {
        let c = baseRGBA(u, v)
        return Vec3(c.x, c.y, c.z)
    }

    func emitted(u: Double, v: Double, point: Vec3) -> Vec3 {
        guard emissive != .zero else { return .zero }
        guard let t = emissiveTex else { return emissive }
        let e = t.sampleColor(u, v)
        return emissive * Vec3(e.x, e.y, e.z)
    }

    // ---------- SurfaceDetail (メッシュから呼ばれる) ----------
    var hasCutout: Bool {
        guard alphaMode != 0 && transmission <= 0 else { return false }    // ガラスは透過で表す
        return baseColor.w < 0.999 || (baseTex?.texture.hasAlpha ?? false)
    }

    func isCutout(u: Double, v: Double) -> Bool {
        let a = baseRGBA(u, v).w
        if alphaMode == 1 { return a < alphaCutoff }       // MASK: しきい値で切り抜き
        return Rand.double() >= a                          // BLEND: 透明度の確率ですり抜ける
    }

    var hasNormalMap: Bool { normalTex != nil }

    func tangentNormal(u: Double, v: Double) -> Vec3? {
        guard let t = normalTex else { return nil }
        let s = t.sample(u, v)
        // 画像の 0〜1 を -1〜1 に戻す。強さ (scale) は x, y にだけ掛ける
        let n = Vec3((s.x * 2 - 1) * normalScale, (s.y * 2 - 1) * normalScale, s.z * 2 - 1)
        return n.lengthSquared > 1e-12 ? n.normalized : nil
    }

    // ---------- 反射・透過の方向を 1 本選ぶ (間接光) ----------
    func scatter(ray: Ray, hit: HitRecord) -> ScatterResult? {
        let rgba = baseRGBA(hit.u, hit.v)
        let albedo = Vec3(rgba.x, rgba.y, rgba.z)
        let (metal, rough) = metallicRoughness(hit.u, hit.v)
        let n = hit.normal
        let dir = ray.direction.normalized
        let cosI = min(1, max(0, -dir.dot(n)))
        let schlick5 = pow(1 - cosI, 5)

        // 1) クリアコート: 表面の透明な塗装層での鏡面反射
        if clearcoat > 0 && Rand.double() < clearcoat * (0.04 + 0.96 * schlick5) {
            return ScatterResult(attenuation: Vec3(1, 1, 1),
                                 scattered: Ray(origin: hit.point, direction: glossy(dir.reflect(normal: n), n, clearcoatRoughness)),
                                 emitted: .zero)
        }

        // 2) 透過 (ガラス): 屈折するか、表面で反射するか
        let tr = transmissionAt(hit.u, hit.v) * (1 - metal)
        if tr > 0 && Rand.double() < tr {
            let eta = hit.frontFace ? 1 / ior : ior
            let sinT2 = eta * eta * (1 - cosI * cosI)
            var r0 = (1 - ior) / (1 + ior); r0 = r0 * r0
            let reflectProb = r0 + (1 - r0) * schlick5
            if sinT2 > 1 || Rand.double() < reflectProb {
                return ScatterResult(attenuation: Vec3(1, 1, 1),
                                     scattered: Ray(origin: hit.point, direction: dir.reflect(normal: n)),
                                     emitted: .zero)
            }
            // スネルの法則で屈折方向を求める
            let perp = eta * (dir + cosI * n)
            let para = -(max(0, 1 - perp.lengthSquared)).squareRoot() * n
            let refr = glossy(perp + para, -n, rough * 0.3)
            return ScatterResult(attenuation: albedo, scattered: Ray(origin: hit.point, direction: refr), emitted: .zero)
        }

        // 3) 鏡面反射 (金属・つや) か 拡散反射 か を確率で選ぶ
        let f0 = Vec3(0.04, 0.04, 0.04) * (1 - metal) + albedo * metal
        let fres = f0 + (Vec3(1, 1, 1) - f0) * schlick5
        let pSpec = min(0.98, max(0.02, metal + (1 - metal) * (fres.x + fres.y + fres.z) / 3))
        if Rand.double() < pSpec {
            let tint = Vec3(1, 1, 1) * (1 - metal) + albedo * metal          // 金属の反射は地の色に染まる
            return ScatterResult(attenuation: tint,
                                 scattered: Ray(origin: hit.point, direction: glossy(dir.reflect(normal: n), n, rough)),
                                 emitted: .zero)
        }
        var d = n + Vec3.randomInUnitSphere().normalized
        if d.lengthSquared < 1e-12 { d = n }
        return ScatterResult(attenuation: albedo, scattered: Ray(origin: hit.point, direction: d.normalized), emitted: .zero)
    }

    /// 理想の反射方向を、粗さに応じてランダムにぼかす (面の裏に潜らないようにする)
    private func glossy(_ ideal: Vec3, _ n: Vec3, _ rough: Double) -> Vec3 {
        guard rough > 0.001 else { return ideal.normalized }
        let r2 = rough * rough
        for _ in 0..<4 {
            let d = (ideal.normalized + r2 * Vec3.randomInUnitSphere()).normalized
            if d.dot(n) > 0 { return d }
        }
        return ideal.normalized
    }

    // ---------- 光源からの直接光 (Cook-Torrance) ----------
    /// 光源方向 l から来た光が、視点方向 v へ反射される割合 × cosθ
    func directLight(hit: HitRecord, toLight lIn: Vec3, view vIn: Vec3) -> Vec3 {
        let n = hit.normal
        let l = lIn.normalized, v = vIn.normalized
        let nDotL = n.dot(l)
        guard nDotL > 0 else { return .zero }
        let rgba = baseRGBA(hit.u, hit.v)
        let albedo = Vec3(rgba.x, rgba.y, rgba.z)
        let (metal, roughRaw) = metallicRoughness(hit.u, hit.v)
        let rough = max(0.05, roughRaw)                 // 0 だと光源が点になりノイズが出るので下限
        let nDotV = max(0.001, n.dot(v))
        let h = (l + v).normalized
        let nDotH = max(0, n.dot(h))
        let vDotH = max(0, v.dot(h))

        let a2 = pow(rough, 4)                          // α = roughness² の 2 乗
        let dd = nDotH * nDotH * (a2 - 1) + 1
        let D = a2 / (.pi * dd * dd + 1e-9)             // GGX: 微小な面の向きの分布
        let k = (rough + 1) * (rough + 1) / 8
        let G = (nDotV / (nDotV * (1 - k) + k)) * (nDotL / (nDotL * (1 - k) + k))   // 影・遮蔽
        let f0 = Vec3(0.04, 0.04, 0.04) * (1 - metal) + albedo * metal
        let F = f0 + (Vec3(1, 1, 1) - f0) * pow(1 - vDotH, 5)                    // フレネル

        let specular = F * (D * G / (4 * nDotV * nDotL + 1e-9))
        let tr = transmissionAt(hit.u, hit.v)
        let kd = (Vec3(1, 1, 1) - F) * ((1 - metal) * (1 - tr))
        // 拡散は他の材質 (Lambert/Phong) と明るさをそろえるため π で割らない
        return (kd * albedo + specular) * nDotL
    }
}
