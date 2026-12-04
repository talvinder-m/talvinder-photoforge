import Foundation
import Vision
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import CoreVideo

/// Subject cut-out, background replacement, portrait blur and smart crop — all with
/// Vision and Core Image built into macOS (no download).
public enum SubjectTools {
    public enum Method: String, Sendable { case subject = "Subject", person = "Person" }

    /// A soft mask of the main subject (white = subject), same size as `image`.
    /// Uses Vision's subject lifting (any object, people, pets); falls back to person
    /// segmentation if subject lifting isn't available on this Mac.
    public static func subjectMask(_ image: CGImage, timeout: Double = 30) -> (mask: CIImage, method: Method)? {
        // Each attempt gets a time limit: if Vision can't finish on this Mac (no suitable
        // hardware), we move on instead of waiting forever.
        if let m = withTimeout(timeout, { foreground(image) }) { return (m, .subject) }
        if let m = withTimeout(timeout, { person(image) }) { return (m, .person) }
        return nil
    }

    static func foreground(_ image: CGImage) -> CIImage? {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let req = VNGenerateForegroundInstanceMaskRequest()
        guard (try? handler.perform([req])) != nil, let obs = req.results?.first, !obs.allInstances.isEmpty,
              let buf = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) else { return nil }
        return CIImage(cvPixelBuffer: buf)
    }

    static func person(_ image: CGImage) -> CIImage? {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let p = VNGeneratePersonSegmentationRequest()
        p.qualityLevel = .accurate
        p.outputPixelFormat = kCVPixelFormatType_OneComponent8
        guard (try? handler.perform([p])) != nil, let buf = p.results?.first?.pixelBuffer else { return nil }
        let m = CIImage(cvPixelBuffer: buf)
        // Person masks come out smaller than the photo: scale to fit.
        let sx = CGFloat(image.width) / m.extent.width, sy = CGFloat(image.height) / m.extent.height
        return m.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    }

    /// Runs `work` on its own thread and waits at most `seconds` for it.
    static func withTimeout<T>(_ seconds: Double, _ work: @escaping () -> T?) -> T? {
        let box = TimeoutBox<T>(), sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async { box.value = work(); sem.signal() }
        return sem.wait(timeout: .now() + seconds) == .timedOut ? nil : box.value
    }

    public enum Background: Equatable, Sendable {
        case transparent
        case color(red: Double, green: Double, blue: Double)
        case blur(radius: Double)
        case image(CGImage)
        public static func == (a: Background, b: Background) -> Bool {
            switch (a, b) {
            case (.transparent, .transparent): true
            case let (.color(r1, g1, b1), .color(r2, g2, b2)): r1 == r2 && g1 == g2 && b1 == b2
            case let (.blur(x), .blur(y)): x == y
            case let (.image(x), .image(y)): x === y
            default: false
            }
        }
    }

    /// The subject over a new background. `edge` softens (−) or tightens (+) the cut edge, in pixels.
    public static func replaceBackground(_ source: CIImage, mask rawMask: CIImage, with bg: Background, edge: Double = 0) -> CIImage {
        let extent = source.extent
        var mask = rawMask.transformed(by: CGAffineTransform(translationX: extent.minX - rawMask.extent.minX,
                                                             y: extent.minY - rawMask.extent.minY))
        if edge < 0 { mask = mask.clampedToExtent().applyingGaussianBlur(sigma: -edge).cropped(to: extent) }
        if edge > 0 { mask = mask.applyingFilter("CIMorphologyMinimum", parameters: ["inputRadius": edge]).cropped(to: extent) }
        let background: CIImage
        switch bg {
        case .transparent:
            background = CIImage(color: .clear).cropped(to: extent)
        case let .color(r, g, b):
            background = CIImage(color: CIColor(red: r, green: g, blue: b)).cropped(to: extent)
        case .blur(let radius):
            // Portrait look: background blurred more the further it is from the subject's edge.
            let f = CIFilter.maskedVariableBlur()
            f.inputImage = source.clampedToExtent()
            f.mask = mask.applyingFilter("CIColorInvert").clampedToExtent()
            f.radius = Float(radius)
            background = (f.outputImage ?? source).cropped(to: extent)
        case .image(let cg):
            // Fill the frame with the new photo (aspect-fill, centred).
            let ci = CIImage(cgImage: cg)
            let s = max(extent.width / ci.extent.width, extent.height / ci.extent.height)
            let scaled = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
            background = scaled.transformed(by: CGAffineTransform(
                translationX: extent.midX - scaled.extent.midX, y: extent.midY - scaled.extent.midY)).cropped(to: extent)
        }
        let f = CIFilter.blendWithMask()
        f.inputImage = source
        f.backgroundImage = background
        f.maskImage = mask
        return (f.outputImage ?? source).cropped(to: extent)
    }

    /// Crop rectangle (normalized, top-left origin) of the given aspect ratio (width/height),
    /// placed over what draws the eye (Vision attention saliency), as large as possible.
    public static func smartCrop(_ image: CGImage, aspect: Double) -> [Double] {
        let W = Double(image.width), H = Double(image.height)
        let imgAspect = W / H
        var w = 1.0, h = 1.0
        if aspect > imgAspect { h = imgAspect / aspect } else { w = aspect / imgAspect }
        // Centre of interest, normalized top-left.
        var cx = 0.5, cy = 0.5
        let found: CGRect? = withTimeout(20) {
            let req = VNGenerateAttentionBasedSaliencyImageRequest()
            guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([req])) != nil,
                  let objs = req.results?.first?.salientObjects, !objs.isEmpty else { return nil }
            return objs.map(\.boundingBox).reduce(objs[0].boundingBox) { $0.union($1) }   // bottom-left origin
        }
        if let box = found { cx = Double(box.midX); cy = 1 - Double(box.midY) }
        let x = min(max(cx - w / 2, 0), 1 - w), y = min(max(cy - h / 2, 0), 1 - h)
        return [x, y, w, h]
    }

    /// One-click enhance: macOS's own analysis of the photo (tone, colour, face balance), baked in.
    public static func autoEnhance(_ image: CIImage) -> CIImage {
        var img = image
        for f in image.autoAdjustmentFilters(options: [.redEye: false]) {
            f.setValue(img, forKey: kCIInputImageKey)
            img = f.outputImage ?? img
        }
        return img.cropped(to: image.extent)
    }
}

final class TimeoutBox<T>: @unchecked Sendable { var value: T?; init() {} }

// MARK: - People (for the creative-tools safety checks)

public extension SubjectTools {
    /// Whether people appear in the photo, and what fraction of the white area of `mask`
    /// (same aspect as the photo) covers a person.
    static func people(in image: CGImage, mask: CGImage?) -> (inPhoto: Bool, maskCoverage: Double) {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let humans = VNDetectHumanRectanglesRequest()
        humans.upperBodyOnly = false
        let faces = VNDetectFaceRectanglesRequest()
        try? handler.perform([humans, faces])
        let found = !(humans.results ?? []).filter { $0.confidence > 0.3 }.isEmpty || !(faces.results ?? []).isEmpty
        guard found, let mask else { return (found, 0) }
        let seg = VNGeneratePersonSegmentationRequest()
        seg.qualityLevel = .balanced
        seg.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try? handler.perform([seg])
        guard let pb = seg.results?.first?.pixelBuffer else { return (found, 0) }
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return (found, 0) }
        var m = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &m, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return (found, 0) }
        ctx.draw(mask, in: CGRect(x: 0, y: 0, width: w, height: h))
        var painted = 0, onPerson = 0
        for y in 0..<h {
            let r = base.advanced(by: y * row).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w where m[y * w + x] > 127 {
                painted += 1
                if r[x] > 127 { onPerson += 1 }
            }
        }
        return (found, painted == 0 ? 0 : Double(onPerson) / Double(painted))
    }
}
