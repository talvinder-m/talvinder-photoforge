import Foundation
import AppKit
import CoreImage
import CoreML
import PFCore
import PFVision
import PFSafety
import PFDiffusion

/// Creative AI: fill from a description, extend, compose, restyle. Runs Stable Diffusion on this
/// Mac (Apple silicon only). Every request and result goes through the safety checks.
extension AppModel {
    static let generatorModel = "StableDiffusion15"

    /// Stable Diffusion needs Apple silicon (it would take many minutes per picture on Intel).
    var canGenerate: Bool {
        #if arch(arm64)
        return machine.memoryGB >= 8
        #else
        return false
        #endif
    }

    func generator() throws -> ImageGenerator {
        if let g = generatorCache as? ImageGenerator { return g }
        let g = try ImageGenerator(resourcesAt: models.url(Self.generatorModel), computeUnits: Self.generatorComputeUnits)
        generatorCache = g
        return g
    }

    /// Neural Engine where the Mac has one (fastest and coolest); otherwise GPU.
    nonisolated static var generatorComputeUnits: MLComputeUnits {
        ProcessInfo.processInfo.environment["PF_SD_UNITS"] == "gpu" ? .cpuAndGPU : .cpuAndNeuralEngine
    }
}

/// The work itself, callable from any thread.
enum Creative {
    enum CreativeError: Error, LocalizedError {
        case blocked(String), nothingPainted
        var errorDescription: String? {
            switch self {
            case .blocked(let r): r
            case .nothingPainted: "Paint over the area to fill first."
            }
        }
    }

    static func check(_ d: PolicyDecision) throws {
        if case .block(let reason, _) = d { throw CreativeError.blocked(reason) }
    }

    /// Second opinion on every result (on top of the generator's own checker).
    static func checkOutput(_ img: CGImage, detector: SensitiveDetector?) throws {
        if let d = detector, (try? d.score(img)) ?? 0 >= 0.6 { throw ImageGenerator.GenError.unsafe }
    }

    static func cg(_ img: CIImage, _ ctx: CIContext) -> CGImage? { ctx.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) }

    static func resized(_ img: CGImage, _ w: Int, _ h: Int, gray: Bool = false) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: gray ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: gray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Bounding box (top-left origin, pixels) of the white part of a grey mask.
    static func maskBox(_ mask: CGImage) -> CGRect? {
        let w = mask.width, h = mask.height
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.draw(mask, in: CGRect(x: 0, y: 0, width: w, height: h))
        var x0 = w, y0 = h, x1 = -1, y1 = -1
        for y in 0..<h { for x in 0..<w where px[y * w + x] > 127 { x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) } }
        return x1 < 0 ? nil : CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    /// Paints new content into the white area of `mask` from a description.
    static func fill(_ photo: CGImage, mask: CGImage, prompt: String, seed: UInt32, generator: ImageGenerator,
                     detector: SensitiveDetector?, policy: GenerativeEditPolicy, context: CIContext,
                     progress: (Double) -> Bool) throws -> CIImage {
        guard let box = maskBox(mask) else { throw CreativeError.nothingPainted }
        let people = SubjectTools.people(in: photo, mask: mask)
        try check(policy.checkCreative(prompt: prompt, personInEditArea: people.maskCoverage > 0.08, personInPhoto: people.inPhoto))
        // A square around the painted area with room for context.
        let W = CGFloat(photo.width), H = CGFloat(photo.height)
        var side = max(box.width, box.height) * 1.8
        side = min(max(side, 512), min(W, H))
        var crop = CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side)
        crop.origin.x = min(max(0, crop.origin.x), W - side); crop.origin.y = min(max(0, crop.origin.y), H - side)
        crop = crop.integral
        guard let part = photo.cropping(to: crop), let maskPart = mask.cropping(to: crop),
              let img512 = resized(part, 512, 512), let mask512 = resized(maskPart, 512, 512, gray: true) else { throw ImageGenerator.GenError.badInput }
        var req = ImageGenerator.Request(prompt: prompt.isEmpty ? "natural background, seamless, high quality photo" : prompt + ", high quality photo, natural light",
                                         image: img512, mask: mask512)
        req.seed = seed
        let out = try generator.generate(req, progress: progress)
        try checkOutput(out, detector: detector)
        // Back to full size; keep every original pixel outside the (softened) painted area.
        let gen = CIImage(cgImage: out).transformed(by: CGAffineTransform(scaleX: crop.width / 512, y: crop.height / 512))
        let ciCrop = CGRect(x: crop.minX, y: H - crop.maxY, width: crop.width, height: crop.height)
        let placed = gen.transformed(by: CGAffineTransform(translationX: ciCrop.minX, y: ciCrop.minY))
        let soft = CIImage(cgImage: mask).applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": max(4, side / 100)])
            .applyingGaussianBlur(sigma: Double(max(3, side / 150))).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
        return placed.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: CIImage(cgImage: photo), kCIInputMaskImageKey: soft])
            .cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
    }

    /// Grows the canvas by the given fractions on each side and paints the new area.
    static func extend(_ photo: CGImage, left: Double, right: Double, top: Double, bottom: Double, prompt: String, seed: UInt32,
                       generator: ImageGenerator, detector: SensitiveDetector?, policy: GenerativeEditPolicy, context: CIContext,
                       progress: (Double) -> Bool) throws -> CIImage {
        let people = SubjectTools.people(in: photo, mask: nil)
        try check(policy.checkCreative(prompt: prompt, personInEditArea: false, personInPhoto: people.inPhoto))
        let W = Double(photo.width), H = Double(photo.height)
        let NW = W * (1 + left + right), NH = H * (1 + top + bottom)
        // Everything at 512 on the longer side, inside a 512 square.
        let s = 512 / max(NW, NH)
        let cw = NW * s, ch = NH * s
        let ox = (512 - cw) / 2, oy = (512 - ch) / 2          // canvas inside the square (top-left)
        let px = ox + left * W * s, py = oy + top * H * s       // photo inside the square (top-left)
        let pw = W * s, ph = H * s
        // Starting picture: the photo with its edges stretched and blurred into the new area.
        let src = CIImage(cgImage: photo).transformed(by: CGAffineTransform(scaleX: s, y: s))
        let placed = src.transformed(by: CGAffineTransform(translationX: px, y: 512 - py - ph))
        let smear = placed.clampedToExtent().applyingGaussianBlur(sigma: 24).cropped(to: CGRect(x: 0, y: 0, width: 512, height: 512))
        let start = placed.composited(over: smear)
        // Mask: white except the photo (inset a little so the seam is repainted).
        let inset = 6.0
        let keep = CIImage(color: .black).cropped(to: CGRect(x: px + inset, y: 512 - py - ph + inset, width: pw - 2 * inset, height: ph - 2 * inset))
        let maskCI = keep.composited(over: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 512, height: 512)))
        guard let img512 = cg(start, context), let maskCG = context.createCGImage(maskCI, from: maskCI.extent),
              let mask512 = resized(maskCG, 512, 512, gray: true) else { throw ImageGenerator.GenError.badInput }
        var req = ImageGenerator.Request(prompt: (prompt.isEmpty ? "seamless continuation of the scene" : prompt) + ", high quality photo, natural",
                                         image: img512, mask: mask512)
        req.seed = seed
        let out = try generator.generate(req, progress: progress)
        try checkOutput(out, detector: detector)
        // New canvas at full size: generated picture scaled up, original photo on top with a soft edge.
        let up = 1 / s
        let gen = CIImage(cgImage: out).cropped(to: CGRect(x: ox, y: 512 - oy - ch, width: cw, height: ch))
            .transformed(by: CGAffineTransform(translationX: -ox, y: -(512 - oy - ch)))
            .transformed(by: CGAffineTransform(scaleX: up, y: up))
        let canvas = CGRect(x: 0, y: 0, width: NW, height: NH)
        let photoRect = CGRect(x: left * W, y: bottom * H, width: W, height: H)
        let feather = max(8, min(W, H) * 0.025)
        let edge = CIImage(color: .white).cropped(to: photoRect.insetBy(dx: feather, dy: feather)).applyingGaussianBlur(sigma: feather / 2.5)
            .cropped(to: canvas)
        let orig = CIImage(cgImage: photo).transformed(by: CGAffineTransform(translationX: photoRect.minX, y: photoRect.minY))
        return orig.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: gen.cropped(to: canvas), kCIInputMaskImageKey: edge])
            .cropped(to: canvas)
    }

    /// Re-imagines a whole picture in a style (strength 0…1). People in it are put back unchanged.
    static func restyle(_ photo: CGImage, prompt: String, strength: Float, keepPeople: Bool, seed: UInt32, generator: ImageGenerator,
                        detector: SensitiveDetector?, policy: GenerativeEditPolicy, context: CIContext,
                        progress: (Double) -> Bool) throws -> CIImage {
        let people = SubjectTools.people(in: photo, mask: nil)
        try check(policy.checkCreative(prompt: prompt, personInEditArea: false, personInPhoto: people.inPhoto))
        guard let img512 = resized(photo, 512, 512) else { throw ImageGenerator.GenError.badInput }
        var req = ImageGenerator.Request(prompt: prompt, image: img512)
        req.strength = strength
        req.seed = seed
        let out = try generator.generate(req, progress: progress)
        try checkOutput(out, detector: detector)
        let W = CGFloat(photo.width), H = CGFloat(photo.height)
        let rect = CGRect(x: 0, y: 0, width: W, height: H)
        var result = CIImage(cgImage: out).transformed(by: CGAffineTransform(scaleX: W / 512, y: H / 512)).cropped(to: rect)
        if keepPeople && people.inPhoto, let personMask = SubjectTools.subjectMask(photo)?.mask {
            let m = personMask.transformed(by: CGAffineTransform(scaleX: W / personMask.extent.width, y: H / personMask.extent.height))
                .applyingGaussianBlur(sigma: Double(min(W, H)) / 300).cropped(to: rect)
            result = CIImage(cgImage: photo).applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: result, kCIInputMaskImageKey: m])
                .cropped(to: rect)
        }
        return result
    }
}
