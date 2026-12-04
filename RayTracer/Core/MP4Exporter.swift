import Foundation
import AVFoundation
import AppKit
import CoreVideo
import CoreMedia

// MARK: - MP4 Exporter
final class MP4Exporter {
    let outputURL: URL
    let width: Int
    let height: Int
    let fps: Double

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var frameIndex: Int = 0

    init(outputURL: URL, width: Int, height: Int, fps: Double) {
        self.outputURL = outputURL
        self.width = width
        self.height = height
        self.fps = fps
    }

    func start() throws {
        // Remove existing file
        try? FileManager.default.removeItem(at: outputURL)

        assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: width * height * 4,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: Int(fps)
            ]
        ]

        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoInput?.expectsMediaDataInRealTime = false

        let sourceAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput!,
            sourcePixelBufferAttributes: sourceAttributes)

        assetWriter!.add(videoInput!)
        assetWriter!.startWriting()
        assetWriter!.startSession(atSourceTime: .zero)
        frameIndex = 0
    }

    func appendFrame(_ image: NSImage) throws {
        guard let videoInput = videoInput,
              let adaptor = pixelBufferAdaptor else { return }

        // Wait until input is ready
        while !videoInput.isReadyForMoreMediaData {
            Thread.sleep(forTimeInterval: 0.01)
        }

        let presentationTime = CMTime(value: CMTimeValue(frameIndex),
                                      timescale: CMTimeScale(fps))
        if let pixelBuffer = pixelBuffer(from: image) {
            adaptor.append(pixelBuffer, withPresentationTime: presentationTime)
        }
        frameIndex += 1
    }

    func finish() async throws -> URL {
        videoInput?.markAsFinished()
        await assetWriter?.finishWriting()
        if let error = assetWriter?.error {
            throw error
        }
        return outputURL
    }

    // MARK: - NSImage → CVPixelBuffer
    private func pixelBuffer(from image: NSImage) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                            kCVPixelFormatType_32BGRA,
                            attrs as CFDictionary, &pixelBuffer)

        guard let pb = pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pb),
            width: width, height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }

        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pb
    }
}
