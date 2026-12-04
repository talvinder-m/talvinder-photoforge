import Foundation
import AppKit
import CoreImage
import CoreML
import PFCore
import PFVision
import PFSafety
import PFDiffusion
import Vision

/// Creative AI: fill from a description, extend, compose, restyle. Runs Stable Diffusion on this
/// Mac (Apple silicon only). Every request and result goes through the safety checks.
extension AppModel {
    nonisolated static let generatorModel = "StableDiffusion15"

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
        switch ProcessInfo.processInfo.environment["PF_SD_UNITS"] {
        case "gpu": return .cpuAndGPU
        case "cpu": return .cpuOnly
        default: return .cpuAndNeuralEngine
        }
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

extension Creative {
    /// Words describing what's in the photos, for the AI's description.
    static func describe(_ photos: [CGImage]) -> String {
        var labels: [String] = []
        for p in photos {
            let req = VNClassifyImageRequest()
            try? VNImageRequestHandler(cgImage: p, options: [:]).perform([req])
            let top = (req.results ?? []).filter { $0.confidence > 0.25 }.prefix(3).map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
            for t in top where !labels.contains(t) { labels.append(t) }
        }
        return labels.isEmpty ? "a natural photo" : "a photo of " + labels.prefix(6).joined(separator: ", ")
    }

    /// One picture from several: the background from one photo, the main subject of each of the
    /// others placed into it (matched lighting, shadows), then optionally blended by the AI.
    /// The subjects themselves are never repainted.
    static func compose(_ photos: [CGImage], background: Int, prompt: String, blend: Float, seed: UInt32,
                        generator: ImageGenerator?, detector: SensitiveDetector?, policy: GenerativeEditPolicy, context: CIContext,
                        progress: (Double) -> Bool) throws -> CIImage {
        guard photos.indices.contains(background) else { throw ImageGenerator.GenError.badInput }
        let bgCG = photos[background]
        let bg = CIImage(cgImage: bgCG)
        let others = photos.indices.filter { $0 != background }
        var out = bg
        var subjectsAlpha = CIImage(color: .clear).cropped(to: bg.extent)
        for (k, i) in others.enumerated() {
            guard let cut = Compositing.cutout(photos[i], context: context) else { continue }
            var p = Compositing.Placement()
            p.center = CGPoint(x: Double(k + 1) / Double(others.count + 1), y: 0.6)
            p.height = others.count > 3 ? 0.42 : 0.55
            out = Compositing.place(cut, onto: out, p, context: context)
            // Where the subject now is (its alpha), for keeping it unchanged later.
            let solid = Compositing.place(cut.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 1), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 1), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)]),
                onto: CIImage(color: .clear).cropped(to: bg.extent), { var q = p; q.harmonize = false; q.shadow = false; return q }(), context: context)
            subjectsAlpha = solid.composited(over: subjectsAlpha)
            guard progress(Double(k + 1) / Double(others.count) * 0.2) else { throw ImageGenerator.GenError.cancelled }
        }
        guard blend > 0.01, let generator else { return out.cropped(to: bg.extent) }
        guard let composite = cg(out.cropped(to: bg.extent), context) else { throw ImageGenerator.GenError.badInput }
        let styled = try restyle(composite, prompt: prompt + ", one coherent photo, consistent lighting, realistic", strength: blend,
                                 keepPeople: false, seed: seed, generator: generator, detector: detector, policy: policy, context: context) {
            progress(0.2 + $0 * 0.8)
        }
        // Subjects back on top, unchanged; the AI only reworks the scene around them.
        let keep = subjectsAlpha.applyingFilter("CIMorphologyMinimum", parameters: ["inputRadius": 2]).applyingGaussianBlur(sigma: 2).cropped(to: bg.extent)
        return out.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: styled, kCIInputMaskImageKey: keep]).cropped(to: bg.extent)
    }
}
