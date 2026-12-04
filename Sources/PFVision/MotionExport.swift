import Foundation
import AVFoundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

/// Writes animation frames as an MP4 video or an animated GIF.
public final class MotionWriter {
    public enum Format: String, CaseIterable, Sendable { case video = "Video (MP4)", gif = "GIF" }
    public enum WriteError: Error, LocalizedError {
        case cannotStart(String)
        public var errorDescription: String? { if case .cannotStart(let s) = self { return "Couldn't write the animation: \(s)" }; return nil }
    }

    let format: Format
    let url: URL
    let fps: Int
    let width: Int, height: Int
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var gif: CGImageDestination?
    private var index = 0
    private let gifMaxSide: Int

    /// `frameCount` is needed for GIFs. GIFs are made smaller (`gifMaxSide`).
    public init(url: URL, format: Format, width: Int, height: Int, fps: Int, frameCount: Int, gifMaxSide: Int = 720) throws {
        self.url = url; self.format = format; self.fps = fps; self.gifMaxSide = gifMaxSide
        try? FileManager.default.removeItem(at: url)
        switch format {
        case .video:
            self.width = width / 2 * 2; self.height = height / 2 * 2
            let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: self.width, AVVideoHeightKey: self.height,
                                           AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: self.width * self.height * 6]]
            let i = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            i.expectsMediaDataInRealTime = false
            let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: self.width, kCVPixelBufferHeightKey as String: self.height])
            guard w.canAdd(i) else { throw WriteError.cannotStart("video input") }
            w.add(i)
            guard w.startWriting() else { throw WriteError.cannotStart(w.error?.localizedDescription ?? "writer") }
            w.startSession(atSourceTime: .zero)
            writer = w; input = i; adaptor = a
        case .gif:
            let s = min(1, Double(gifMaxSide) / Double(max(width, height)))
            self.width = Int(Double(width) * s); self.height = Int(Double(height) * s)
            guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frameCount, nil) else {
                throw WriteError.cannotStart("GIF")
            }
            CGImageDestinationSetProperties(d, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            gif = d
        }
    }

    public func add(_ image: CGImage) throws {
        defer { index += 1 }
        switch format {
        case .video:
            guard let input, let adaptor, let pool = adaptor.pixelBufferPool else { throw WriteError.cannotStart("pixel buffers") }
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb else { throw WriteError.cannotStart("pixel buffer") }
            CVPixelBufferLockBaseAddress(pb, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            ctx?.interpolationQuality = .high
            ctx?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(pb, [])
            guard adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps))) else {
                throw WriteError.cannotStart(writer?.error?.localizedDescription ?? "append")
            }
        case .gif:
            guard let gif else { return }
            var frame = image
            if image.width != width, let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                frame = ctx.makeImage() ?? image
            }
            CGImageDestinationAddImage(gif, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / Double(fps)]] as CFDictionary)
        }
    }

    public func finish() throws {
        switch format {
        case .video:
            input?.markAsFinished()
            let sem = DispatchSemaphore(value: 0)
            writer?.finishWriting { sem.signal() }
            sem.wait()
            if let w = writer, w.status != .completed { throw WriteError.cannotStart(w.error?.localizedDescription ?? "finish") }
        case .gif:
            guard let gif, CGImageDestinationFinalize(gif) else { throw WriteError.cannotStart("GIF finish") }
        }
    }
}
