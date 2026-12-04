import Foundation
import CoreML
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import Vision
import CoreVideo

/// Old-photo restoration, on this Mac.
///  • Repair: fixes fading and colour casts, reduces noise, removes dust specks (Core Image, no download).
///  • Faces: GFPGAN v1.4 sharpens and repairs each face (downloaded model).
///  • Colourise: turns black-and-white into colour (downloaded model).
public enum RestoreTools {

    /// Fading and colour cast: stretches each colour channel to its full range (ignoring the
    /// darkest and brightest 0.5 %), then lets macOS fine-tune tone.
    public static func fixFading(_ image: CIImage, context: CIContext) -> CIImage {
        let small = image.transformed(by: CGAffineTransform(scaleX: min(1, 512 / image.extent.width), y: min(1, 512 / image.extent.width)))
        guard let cg = context.createCGImage(small, from: small.extent) else { return image }
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var lo = [CGFloat](repeating: 0, count: 3), hi = [CGFloat](repeating: 1, count: 3)
        for c in 0..<3 {
            var hist = [Int](repeating: 0, count: 256)
            for i in stride(from: c, to: px.count, by: 4) { hist[Int(px[i])] += 1 }
            let n = w * h, cut = max(1, n / 200)
            var acc = 0, l = 0, u = 255
            for v in 0..<256 { acc += hist[v]; if acc >= cut { l = v; break } }
            acc = 0
            for v in stride(from: 255, through: 0, by: -1) { acc += hist[v]; if acc >= cut { u = v; break } }
            if u - l > 20 { lo[c] = CGFloat(l) / 255; hi[c] = CGFloat(u) / 255 }
        }
        let m = CIFilter.colorMatrix()
        m.inputImage = image
        func scale(_ c: Int) -> CGFloat { 1 / max(0.05, hi[c] - lo[c]) }
        m.rVector = CIVector(x: scale(0), y: 0, z: 0, w: 0)
        m.gVector = CIVector(x: 0, y: scale(1), z: 0, w: 0)
        m.bVector = CIVector(x: 0, y: 0, z: scale(2), w: 0)
        m.biasVector = CIVector(x: -lo[0] * scale(0), y: -lo[1] * scale(1), z: -lo[2] * scale(2), w: 0)
        let stretched = (m.outputImage ?? image).cropped(to: image.extent)
        return SubjectTools.autoEnhance(stretched)
    }

    /// Grain and noise.
    public static func denoise(_ image: CIImage, amount: Double) -> CIImage {
        guard amount > 0 else { return image }
        let f = CIFilter.noiseReduction()
        f.inputImage = image
        f.noiseLevel = Float(0.01 + 0.05 * amount)
        f.sharpness = Float(0.4)
        return (f.outputImage ?? image).cropped(to: image.extent)
    }

    /// Dust and small specks: replaced by a local median only where a pixel stands out sharply.
    public static func removeDust(_ image: CIImage) -> CIImage {
        let median = image.applyingFilter("CIMedianFilter").applyingFilter("CIMedianFilter").cropped(to: image.extent)
        // Where |image − median| is large, use the median.
        let diff = image.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: median])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.33, y: 0.33, z: 0.33, w: 0), "inputGVector": CIVector(x: 0.33, y: 0.33, z: 0.33, w: 0),
                "inputBVector": CIVector(x: 0.33, y: 0.33, z: 0.33, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
            .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 12, kCIInputBrightnessKey: -0.9])
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 1.5])
            .cropped(to: image.extent)
        let f = CIFilter.blendWithMask()
        f.inputImage = median; f.backgroundImage = image; f.maskImage = diff
        return (f.outputImage ?? image).cropped(to: image.extent)
    }
}

// MARK: - Faces (GFPGAN)

/// Repairs faces with GFPGAN: each face is aligned to the model's 512×512 template using five
/// landmarks (eyes, nose, mouth corners), restored, and blended back with a soft edge.
public final class FaceRestorer: @unchecked Sendable {
    private let model: MLModel
    private let lock = NSLock()
    /// The 5-point template GFPGAN was trained with (512×512, top-left origin).
    static let template: [CGPoint] = [CGPoint(x: 192.98138, y: 239.94708), CGPoint(x: 318.90277, y: 240.1936),
                                      CGPoint(x: 256.63416, y: 314.01935), CGPoint(x: 201.26117, y: 371.41043),
                                      CGPoint(x: 313.08905, y: 371.15118)]

    public init(compiledModelURL url: URL, computeUnits: MLComputeUnits) throws {
        let cfg = MLModelConfiguration(); cfg.computeUnits = computeUnits
        model = try MLModel(contentsOf: url, configuration: cfg)
    }

    /// Restores every face found; `strength` 0…1 blends with the original. Returns the image and face count.
    public func restore(_ image: CGImage, strength: Double = 0.85, context: CIContext) throws -> (CIImage, Int) {
        let W = CGFloat(image.width), H = CGFloat(image.height)
        let req = VNDetectFaceLandmarksRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
        var out = CIImage(cgImage: image)
        var n = 0
        for face in req.results ?? [] {
            guard let pts = Self.fivePoints(face, width: W, height: H), face.boundingBox.width * W >= 24 else { continue }
            // Similarity transform from photo (top-left coords) to template.
            guard let t = Self.similarity(from: pts, to: Self.template) else { continue }
            // Core Image uses bottom-left: flip, map, flip into the 512 tile.
            let toTile = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: H)          // CI → top-left
                .concatenating(t)                                                         // → template (top-left)
                .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 512)) // → CI tile
            let tile = CIImage(cgImage: image).clampedToExtent().transformed(by: toTile).cropped(to: CGRect(x: 0, y: 0, width: 512, height: 512))
            guard let tileCG = context.createCGImage(tile, from: tile.extent),
                  let buf = Self.pixelBuffer(tileCG) else { continue }
            lock.lock()
            let res = try? model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: buf)]))
            lock.unlock()
            guard let ob = res?.featureValue(for: "output")?.imageBufferValue else { continue }
            let restored = CIImage(cvPixelBuffer: ob)
            // Soft oval mask in tile space, then everything back into the photo.
            let mask = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: 256, y: 512 - 290), "inputRadius0": 150, "inputRadius1": 235,
                "inputColor0": CIColor(red: strength, green: strength, blue: strength), "inputColor1": CIColor.black])!
                .outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 512, height: 512))
            let back = toTile.inverted()
            let f = CIFilter.blendWithMask()
            f.inputImage = restored.transformed(by: back)
            f.backgroundImage = out
            f.maskImage = mask.transformed(by: back)
            out = (f.outputImage ?? out).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
            n += 1
        }
        return (out, n)
    }

    /// Eyes, nose tip and mouth corners in top-left pixel coordinates (left-to-right in the photo).
    static func fivePoints(_ face: VNFaceObservation, width W: CGFloat, height H: CGFloat) -> [CGPoint]? {
        guard let lm = face.landmarks, let le = lm.leftEye, let re = lm.rightEye, let nose = lm.nose, let lips = lm.outerLips else { return nil }
        let size = CGSize(width: W, height: H)
        func pts(_ r: VNFaceLandmarkRegion2D) -> [CGPoint] { r.pointsInImage(imageSize: size).map { CGPoint(x: $0.x, y: H - $0.y) } }
        func centre(_ p: [CGPoint]) -> CGPoint { CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count)) }
        let eyes = [centre(pts(le)), centre(pts(re))].sorted { $0.x < $1.x }
        let n = pts(nose)
        guard let tip = n.max(by: { $0.y < $1.y }) else { return nil }          // lowest nose point ≈ tip
        let m = pts(lips)
        guard let ml = m.min(by: { $0.x < $1.x }), let mr = m.max(by: { $0.x < $1.x }) else { return nil }
        return [eyes[0], eyes[1], CGPoint(x: (tip.x + centre(n).x) / 2, y: tip.y), ml, mr]
    }

    /// Least-squares similarity transform (rotation, uniform scale, translation) mapping a → b.
    static func similarity(from a: [CGPoint], to b: [CGPoint]) -> CGAffineTransform? {
        let n = CGFloat(a.count)
        let ma = CGPoint(x: a.map(\.x).reduce(0, +) / n, y: a.map(\.y).reduce(0, +) / n)
        let mb = CGPoint(x: b.map(\.x).reduce(0, +) / n, y: b.map(\.y).reduce(0, +) / n)
        var sxx: CGFloat = 0, sxy: CGFloat = 0, norm: CGFloat = 0
        for (p, q) in zip(a, b) {
            let px = p.x - ma.x, py = p.y - ma.y, qx = q.x - mb.x, qy = q.y - mb.y
            sxx += px * qx + py * qy
            sxy += px * qy - py * qx
            norm += px * px + py * py
        }
        guard norm > 1e-6 else { return nil }
        let c = sxx / norm, s = sxy / norm
        // [c −s; s c] p + t
        let tx = mb.x - (c * ma.x - s * ma.y), ty = mb.y - (s * ma.x + c * ma.y)
        return CGAffineTransform(a: c, b: s, c: -s, d: c, tx: tx, ty: ty)
    }

    static func pixelBuffer(_ cg: CGImage) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil, cg.width, cg.height, kCVPixelFormatType_32BGRA, attrs, &pb) == kCVReturnSuccess, let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, []); defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: cg.width, height: cg.height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buf), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return buf
    }
}

// MARK: - Colourise

/// Black-and-white → colour: the model predicts colour (a, b in Lab) from brightness (L) at
/// 256×256; the colour is scaled up and combined with the photo's own full-resolution brightness.
public final class Colorizer: @unchecked Sendable {
    /// Diagnostics only (self-test).
    nonisolated(unsafe) public static var debug: ((String) -> Void)?
    private let model: MLModel
    private let lock = NSLock()

    public init(compiledModelURL url: URL, computeUnits: MLComputeUnits) throws {
        let cfg = MLModelConfiguration(); cfg.computeUnits = computeUnits
        model = try MLModel(contentsOf: url, configuration: cfg)
    }

    public func colorize(_ image: CIImage, saturation: Double = 1, context: CIContext) throws -> CIImage {
        let ext = image.extent
        // Brightness at 256×256 (Lab L, 0…100).
        let lab = image.applyingFilter("CIConvertRGBtoLab", parameters: ["inputNormalize": false])
        let small = lab.transformed(by: CGAffineTransform(scaleX: 256 / ext.width, y: 256 / ext.height))
        var px = [Float](repeating: 0, count: 256 * 256 * 4)
        context.render(small, toBitmap: &px, rowBytes: 256 * 16, bounds: CGRect(x: small.extent.minX, y: small.extent.minY, width: 256, height: 256),
                       format: .RGBAf, colorSpace: nil)
        let L = try MLMultiArray(shape: [1, 1, 256, 256], dataType: .float32)
        let lp = L.dataPointer.bindMemory(to: Float.self, capacity: 256 * 256)
        // The model wants the top row first; flip if this renderer writes bottom row first.
        let topDown = Self.rendersTopDown(context)
        for y in 0..<256 { for x in 0..<256 { lp[y * 256 + x] = px[((topDown ? y : 255 - y) * 256 + x) * 4] } }
        lock.lock()
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["L": MLFeatureValue(multiArray: L)]))
        lock.unlock()
        guard let ab = out.featureValue(for: "ab")?.multiArrayValue else { throw CocoaError(.coderValueNotFound) }
        if let d = Self.debug {
            let ls = (0..<256 * 256).map { lp[$0] }
            var a0: Float = 1e9, a1: Float = -1e9, b0: Float = 1e9, b1: Float = -1e9
            for y in stride(from: 0, to: 256, by: 8) { for x in stride(from: 0, to: 256, by: 8) {
                let a = ab[[0, 0, y, x] as [NSNumber]].floatValue, b = ab[[0, 1, y, x] as [NSNumber]].floatValue
                a0 = min(a0, a); a1 = max(a1, a); b0 = min(b0, b); b1 = max(b1, b)
            } }
            d("L in \(ls.min() ?? 0)…\(ls.max() ?? 0) topDown \(topDown); a \(a0)…\(a1) b \(b0)…\(b1); output shape \(ab.shape)")
        }
        // a, b back into a float image (same row order as read), scaled to the photo.
        var abPx = [Float](repeating: 0, count: 256 * 256 * 4)
        for y in 0..<256 { for x in 0..<256 {
            let i = (y * 256 + x) * 4      // CIImage(bitmapData:) reads the top row first
            abPx[i + 1] = ab[[0, 0, y, x] as [NSNumber]].floatValue * Float(saturation)
            abPx[i + 2] = ab[[0, 1, y, x] as [NSNumber]].floatValue * Float(saturation)
            abPx[i + 3] = 0       // premultiplied with zero alpha = pure addition of a and b
        } }
        let abImg = CIImage(bitmapData: Data(bytes: abPx, count: abPx.count * 4), bytesPerRow: 256 * 16,
                            size: CGSize(width: 256, height: 256), format: .RGBAf, colorSpace: nil)
            .transformed(by: CGAffineTransform(scaleX: ext.width / 256, y: ext.height / 256))
            .transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))
        // L from the full-resolution photo, a and b from the model.
        let combined = lab.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
            .applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: abImg])
        return combined.applyingFilter("CIConvertLabToRGB", parameters: ["inputNormalize": false]).cropped(to: ext)
    }

    /// Whether `render(_:toBitmap:)` writes the top row first (checked once with a two-pixel image).
    static func rendersTopDown(_ context: CIContext) -> Bool {
        let top = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: CGRect(x: 0, y: 1, width: 1, height: 1))
        let img = top.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 2)))
        var px = [Float](repeating: 0, count: 8)
        context.render(img, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 2), format: .RGBAf, colorSpace: nil)
        return px[0] > 0.5
    }
}
