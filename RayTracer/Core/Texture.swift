import Foundation
import AppKit
import simd

// MARK: - Texture Protocol
protocol Texture: AnyObject {
    func sample(u: Double, v: Double, point: Vec3) -> Vec3
}

// MARK: - Solid Color Texture
final class SolidTexture: Texture {
    let color: Vec3
    init(_ color: Vec3) { self.color = color }
    func sample(u: Double, v: Double, point: Vec3) -> Vec3 { color }
}

// MARK: - Checkerboard Texture
final class CheckerTexture: Texture {
    let a: Texture
    let b: Texture
    let scale: Double

    init(a: Texture, b: Texture, scale: Double = 10.0) {
        self.a = a; self.b = b; self.scale = scale
    }
    func sample(u: Double, v: Double, point: Vec3) -> Vec3 {
        // 空間を一辺 π/scale の立方体に区切り、X+Y+Z のマスの番号が偶数か奇数かで色を決める。
        // (以前の sin の積は、y=0 の床では常に 0 になり市松にならなかった)
        let s = scale / Double.pi
        let n = Int(floor(point.x * s)) + Int(floor(point.y * s)) + Int(floor(point.z * s))
        return (n & 1) == 0 ? a.sample(u: u, v: v, point: point)
                            : b.sample(u: u, v: v, point: point)
    }
}

// MARK: - Grid Texture (床の格子線)
// 地面 (XZ 平面) に一定間隔で細い線を引く。線の太さ分だけ「線の色」、それ以外は「地の色」。
final class GridTexture: Texture {
    let base: Vec3, line: Vec3
    let spacing: Double     // 線の間隔
    let width: Double       // 線の太さ (ワールド単位)
    init(base: Vec3, line: Vec3, spacing: Double, width: Double) {
        self.base = base; self.line = line; self.spacing = spacing; self.width = width
    }
    func sample(u: Double, v: Double, point: Vec3) -> Vec3 {
        // 最も近い格子線までの距離 (X方向とZ方向)
        func dist(_ x: Double) -> Double { abs(x - (x / spacing).rounded() * spacing) }
        let onLine = dist(point.x) < width / 2 || dist(point.z) < width / 2
        guard onLine else { return base }
        // 遠くの線はちらつく(エイリアシング)ので、原点から離れるほど地の色に溶かす
        let r = hypot(point.x, point.z)
        let f = 1 - min(1, max(0, (r - 12) / 40))
        return base + f * (line - base)
    }
}

// MARK: - Image Texture
final class ImageTexture: Texture {
    let pixels: [Vec3]
    let width: Int
    let height: Int
    let uvScale: Vec3
    let uvOffset: Vec3
    private let wrapMode: WrapMode

    enum WrapMode { case `repeat`, clamp, mirror }

    init?(config: TextureConfig, basePath: String) {
        let path = basePath + "/" + config.file
        guard let nsImage = NSImage(contentsOfFile: path),
              let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            // Try relative path
            guard let nsImage2 = NSImage(contentsOfFile: config.file),
                  let cg2 = nsImage2.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                print("⚠️ Cannot load texture: \(path)")
                return nil
            }
            self.width  = cg2.width
            self.height = cg2.height
            self.pixels = ImageTexture.extractPixels(from: cg2, w: cg2.width, h: cg2.height)
            self.uvScale  = config.uvScale.map { Vec3($0[0], $0[1], 0) } ?? Vec3(1,1,0)
            self.uvOffset = config.uvOffset.map { Vec3($0[0], $0[1], 0) } ?? .zero
            switch config.wrapMode ?? "repeat" {
            case "clamp":  self.wrapMode = .clamp
            case "mirror": self.wrapMode = .mirror
            default:       self.wrapMode = .repeat
            }
            return
        }
        self.width  = cgImage.width
        self.height = cgImage.height
        self.pixels = ImageTexture.extractPixels(from: cgImage, w: cgImage.width, h: cgImage.height)
        self.uvScale  = config.uvScale.map { Vec3($0[0], $0[1], 0) } ?? Vec3(1,1,0)
        self.uvOffset = config.uvOffset.map { Vec3($0[0], $0[1], 0) } ?? .zero
        switch config.wrapMode ?? "repeat" {
        case "clamp":  self.wrapMode = .clamp
        case "mirror": self.wrapMode = .mirror
        default:       self.wrapMode = .repeat
        }
    }

    private static func extractPixels(from cgImage: CGImage, w: Int, h: Int) -> [Vec3] {
        let bytesPerPixel = 4
        var rawBytes = [UInt8](repeating: 0, count: w * h * bytesPerPixel)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: &rawBytes, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * bytesPerPixel,
                                      space: colorSpace, bitmapInfo: bitmapInfo) else {
            return []
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        var pixels = [Vec3](repeating: .zero, count: w * h)
        for i in 0..<w*h {
            let base = i * 4
            pixels[i] = Vec3(Double(rawBytes[base])/255.0,
                             Double(rawBytes[base+1])/255.0,
                             Double(rawBytes[base+2])/255.0)
        }
        return pixels
    }

    func sample(u: Double, v: Double, point: Vec3) -> Vec3 {
        guard !pixels.isEmpty else { return Vec3(1,0,1) } // Magenta = missing texture
        var su = u * uvScale.x + uvOffset.x
        var sv = v * uvScale.y + uvOffset.y
        switch wrapMode {
        case .repeat: su = su - floor(su); sv = sv - floor(sv)
        case .clamp:  su = min(max(su, 0), 1); sv = min(max(sv, 0), 1)
        case .mirror:
            su = abs(su - 2 * floor((su + 1) / 2))
            sv = abs(sv - 2 * floor((sv + 1) / 2))
        }
        let ix = min(Int(su * Double(width)),  width  - 1)
        let iy = min(Int((1 - sv) * Double(height)), height - 1)
        return pixels[iy * width + ix]
    }
}

// MARK: - Normal Map
final class NormalMapTexture: Texture {
    private let base: ImageTexture
    init?(config: TextureConfig, basePath: String) {
        guard let img = ImageTexture(config: config, basePath: basePath) else { return nil }
        self.base = img
    }
    func sample(u: Double, v: Double, point: Vec3) -> Vec3 {
        let c = base.sample(u: u, v: v, point: point)
        // Convert from [0,1] to [-1,1] normal space
        return (2.0 * c - Vec3(1,1,1)).normalized
    }
}

// MARK: - Gradient Texture
final class GradientTexture: Texture {
    let colorA: Vec3
    let colorB: Vec3
    init(a: Vec3, b: Vec3) { colorA = a; colorB = b }
    func sample(u: Double, v: Double, point: Vec3) -> Vec3 {
        let t = (point.y + 1) * 0.5
        return (1-t) * colorA + t * colorB
    }
}

// MARK: - Texture Cache
final class TextureCache {
    static let shared = TextureCache()
    private var cache: [String: Texture] = [:]
    private var basePath: String = ""

    func setBasePath(_ path: String) { basePath = path }

    func texture(for config: TextureConfig) -> Texture? {
        let key = config.file + (config.uvScale.map { "\($0)" } ?? "")
        if let cached = cache[key] { return cached }
        if let tex = ImageTexture(config: config, basePath: basePath) {
            cache[key] = tex
            return tex
        }
        return nil
    }

    func clear() { cache.removeAll() }
}
