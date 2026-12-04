import Foundation
import AppKit
import simd

// MARK: - Render Engine
final class RenderEngine {
    let sceneLoader: SceneLoader
    var onProgress: ((Double, NSImage?) -> Void)?
    var onComplete: ((NSImage) -> Void)?
    var isCancelled = false

    private var renderTask: Task<Void, Never>?

    init(sceneLoader: SceneLoader) {
        self.sceneLoader = sceneLoader
    }

    // MARK: - Render Single Frame
    func renderFrame(at time: Double = 0) async -> NSImage? {
        isCancelled = false
        let settings = sceneLoader.settings
        let W = settings.width, H = settings.height
        let spp = settings.samplesPerPixel

        let (world, camera) = sceneLoader.buildWorld(at: time)
        let integrator = Integrator(
            maxDepth: settings.maxDepth,
            lights: LightFactory.makeLights(from: sceneLoader.sceneFile.lights, time: time),
            skybox: sceneLoader.skybox)

        let toneMap: ToneMapping
        switch settings.toneMapping {
        case "reinhard": toneMap = .reinhard
        case "aces":     toneMap = .aces
        default:         toneMap = .none
        }

        var buffer = PixelBuffer(width: W, height: H)
        var accumulator = [Vec3](repeating: .zero, count: W * H)

        let tileSize = 32
        let tilesX = (W + tileSize - 1) / tileSize
        let tilesY = (H + tileSize - 1) / tileSize
        let totalTiles = tilesX * tilesY

        for pass in 0..<spp {
            if isCancelled { break }
            // Parallel tile rendering
            await withTaskGroup(of: (Int, [(Int, Int, Vec3)]).self) { group in
                for ty in 0..<tilesY {
                    for tx in 0..<tilesX {
                        let tileIdx = ty * tilesX + tx
                        group.addTask { [W, H, tileSize] in
                            var samples: [(Int, Int, Vec3)] = []
                            let x0 = tx * tileSize, x1 = min(x0 + tileSize, W)
                            let y0 = ty * tileSize, y1 = min(y0 + tileSize, H)
                            for y in y0..<y1 {
                                for x in x0..<x1 {
                                    let u = (Double(x) + Rand.double()) / Double(W - 1)
                                    let v = (Double(y) + Rand.double()) / Double(H - 1)
                                    let ray = camera.getRay(s: u, t: v)
                                    let c = integrator.color(ray: ray, world: world)
                                    samples.append((x, y, c))
                                }
                            }
                            return (tileIdx, samples)
                        }
                    }
                }
                for await (_, samples) in group {
                    for (x, y, c) in samples {
                        let i = y * W + x
                        accumulator[i] = accumulator[i] + c
                    }
                }
            }

            // Update preview every 4 passes
            if pass % 4 == 0 || pass == spp - 1 {
                let currentPass = pass + 1
                for y in 0..<H {
                    for x in 0..<W {
                        let i = y * W + x
                        var c = accumulator[i] / Double(currentPass)
                        c = toneMap.apply(c)
                        c = applyGamma(c, gamma: settings.gamma)
                        buffer.setPixel(x: x, y: H - 1 - y, color: c.clamped)
                    }
                }
                let progress = Double(currentPass) / Double(spp)
                let image = makeNSImage(from: &buffer)
                await MainActor.run { [progress, image] in
                    self.onProgress?(progress, image)
                }
            }
        }

        // Final image
        let finalPass = min(spp, spp)
        for y in 0..<H {
            for x in 0..<W {
                let i = y * W + x
                var c = accumulator[i] / Double(finalPass)
                c = toneMap.apply(c)
                c = applyGamma(c, gamma: settings.gamma)
                buffer.setPixel(x: x, y: H - 1 - y, color: c.clamped)
            }
        }

        return makeNSImage(from: &buffer)
    }

    // MARK: - Render Animation
    func renderAnimation(outputDir: URL, progressCallback: @escaping (Int, Int, NSImage?) -> Void) async {
        guard let anim = sceneLoader.animation else { return }
        let fps = anim.fps
        let duration = anim.duration
        let startTime = anim.startTime ?? 0
        let endTime = anim.endTime ?? duration

        let totalFrames = Int((endTime - startTime) * fps)
        for frameIdx in 0..<totalFrames {
            if isCancelled { break }
            let time = startTime + Double(frameIdx) / fps
            if let image = await renderFrame(at: time) {
                let frameName = String(format: "frame_%04d.png", frameIdx)
                let frameURL = outputDir.appendingPathComponent(frameName)
                savePNG(image: image, to: frameURL)
                progressCallback(frameIdx, totalFrames, image)
            }
        }
    }

    // MARK: - Quick Preview (low quality)
    func renderPreview(at time: Double = 0) async -> NSImage? {
        let settings = sceneLoader.settings
        let scale = 0.25
        let W = max(1, Int(Double(settings.width) * scale))
        let H = max(1, Int(Double(settings.height) * scale))

        let (world, camera) = sceneLoader.buildWorld(at: time)
        let integrator = Integrator(
            maxDepth: 4,
            lights: LightFactory.makeLights(from: sceneLoader.sceneFile.lights, time: time),
            skybox: sceneLoader.skybox)

        var buffer = PixelBuffer(width: W, height: H)
        let aspect = Double(W) / Double(H)

        await withTaskGroup(of: [(Int, Int, Vec3)].self) { group in
            let tileSize = 16
            let tilesX = (W + tileSize - 1) / tileSize
            let tilesY = (H + tileSize - 1) / tileSize

            for ty in 0..<tilesY {
                for tx in 0..<tilesX {
                    group.addTask { [W, H, tileSize] in
                        var samples: [(Int, Int, Vec3)] = []
                        let x0 = tx * tileSize, x1 = min(x0 + tileSize, W)
                        let y0 = ty * tileSize, y1 = min(y0 + tileSize, H)
                        for y in y0..<y1 {
                            for x in x0..<x1 {
                                let u = Double(x) / Double(W - 1)
                                let v = Double(y) / Double(H - 1)
                                let ray = camera.getRay(s: u, t: v)
                                let c = integrator.color(ray: ray, world: world)
                                samples.append((x, y, c))
                            }
                        }
                        return samples
                    }
                }
            }
            for await samples in group {
                for (x, y, c) in samples {
                    var col = ToneMapping.aces.apply(c)
                    col = applyGamma(col, gamma: 2.2)
                    buffer.setPixel(x: x, y: H - 1 - y, color: col.clamped)
                }
            }
        }
        return makeNSImage(from: &buffer)
    }

    func cancel() { isCancelled = true }
}

// MARK: - Image Helpers
func makeNSImage(from buffer: inout PixelBuffer) -> NSImage? {
    let bitsPerComponent = 8
    let bytesPerRow = buffer.width * 4
    guard let cgCtx = CGContext(
        data: &buffer.data,
        width: buffer.width,
        height: buffer.height,
        bitsPerComponent: bitsPerComponent,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    guard let cgImage = cgCtx.makeImage() else { return nil }
    return NSImage(cgImage: cgImage, size: NSSize(width: buffer.width, height: buffer.height))
}

func savePNG(image: NSImage, to url: URL) {
    guard let tiff = image.tiffRepresentation,
          let bitmap = NSBitmapImageRep(data: tiff),
          let png = bitmap.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: url)
}
