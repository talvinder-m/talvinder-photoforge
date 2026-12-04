import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import CoreText

/// Putting a person or object from one photo into another, and photo collages.
public enum Compositing {
    /// The main subject of a photo with a see-through background, trimmed to its outline's box.
    public static func cutout(_ image: CGImage, context: CIContext) -> CIImage? {
        guard let mask = SubjectTools.subjectMask(image)?.mask else { return nil }
        let src = CIImage(cgImage: image)
        let cut = SubjectTools.replaceBackground(src, mask: mask, with: .transparent)
        // Box around the subject: scan a small copy of the mask.
        let s = min(1, 256 / max(src.extent.width, src.extent.height))
        let small = mask.transformed(by: CGAffineTransform(scaleX: s * src.extent.width / mask.extent.width, y: s * src.extent.height / mask.extent.height))
        guard let cg = context.createCGImage(small, from: small.extent) else { return cut }
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h { for x in 0..<w where px[y * w + x] > 64 { minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) } }
        guard maxX >= minX else { return nil }
        // Rows in `px` are top-down; Core Image is bottom-up.
        let box = CGRect(x: CGFloat(minX) / s, y: CGFloat(h - 1 - maxY) / s, width: CGFloat(maxX - minX + 1) / s, height: CGFloat(maxY - minY + 1) / s)
            .insetBy(dx: -4 / s, dy: -4 / s).intersection(src.extent)
        let c = cut.cropped(to: box)
        return c.transformed(by: CGAffineTransform(translationX: -box.minX, y: -box.minY))
    }

    public struct Placement: Equatable, Sendable {
        /// Centre of the subject, normalized (0…1, top-left origin) in the background.
        public var center = CGPoint(x: 0.5, y: 0.6)
        /// Subject height as a fraction of the background height.
        public var height: Double = 0.5
        public var flipped = false
        /// Match the subject's colours and brightness to the new scene.
        public var harmonize = true
        /// Soft shadow under the subject.
        public var shadow = true
        public init() {}
    }

    /// The subject placed into the background. Both images in Core Image coordinates.
    public static func place(_ subject: CIImage, onto background: CIImage, _ p: Placement, context: CIContext) -> CIImage {
        let bg = background.extent
        let s = CGFloat(p.height) * bg.height / max(1, subject.extent.height)
        var t = CGAffineTransform(scaleX: p.flipped ? -s : s, y: s)
        if p.flipped { t = t.translatedBy(x: -subject.extent.width, y: 0) }
        var sub = subject.transformed(by: t)
        let cx = bg.minX + p.center.x * bg.width, cy = bg.minY + (1 - p.center.y) * bg.height
        sub = sub.transformed(by: CGAffineTransform(translationX: cx - sub.extent.midX, y: cy - sub.extent.midY))
        if p.harmonize { sub = harmonized(sub, to: background, context: context) }
        var out = background
        if p.shadow {
            let alpha = sub.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.45)])
            // Squashed to the ground and softened.
            let h = sub.extent.height, base = sub.extent.minY
            let shadow = alpha.transformed(by: CGAffineTransform(translationX: 0, y: -base)
                .concatenating(CGAffineTransform(a: 1, b: 0, c: 0.6, d: 0.22, tx: 0, ty: 0))
                .concatenating(CGAffineTransform(translationX: h * 0.02, y: base)))
                .applyingGaussianBlur(sigma: Double(h) * 0.02)
            out = shadow.composited(over: out)
            // Contact shadow right under the subject, where it meets the ground.
            let w = sub.extent.width * 0.75
            let contact = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.5))
                .cropped(to: CGRect(x: sub.extent.midX - w / 2, y: base - h * 0.03, width: w, height: h * 0.06))
                .applyingGaussianBlur(sigma: Double(h) * 0.015)
            out = contact.composited(over: out)
        }
        return sub.composited(over: out).cropped(to: bg)
    }

    /// Nudges the subject's average colour and contrast halfway towards the background's.
    static func harmonized(_ sub: CIImage, to bg: CIImage, context: CIContext) -> CIImage {
        func stats(_ img: CIImage, _ rect: CGRect) -> (mean: SIMD3<Double>, sd: SIMD3<Double>)? {
            func avg(_ i: CIImage) -> [Float]? {
                var px = [Float](repeating: 0, count: 4)
                let f = CIFilter.areaAverage(); f.inputImage = i; f.extent = rect
                guard let o = f.outputImage else { return nil }
                context.render(o, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                return px
            }
            guard let m = avg(img), m[3] > 0.01,
                  let m2 = avg(img.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: img])) else { return nil }
            let a = Double(m[3])
            let mean = SIMD3(Double(m[0]), Double(m[1]), Double(m[2])) / a
            let sq = SIMD3(Double(m2[0]), Double(m2[1]), Double(m2[2])) / a
            return (mean, SIMD3(sqrt(max(1e-6, sq.x - mean.x * mean.x)), sqrt(max(1e-6, sq.y - mean.y * mean.y)), sqrt(max(1e-6, sq.z - mean.z * mean.z))))
        }
        let around = sub.extent.insetBy(dx: -sub.extent.width * 0.5, dy: -sub.extent.height * 0.3).intersection(bg.extent)
        guard let s = stats(sub, sub.extent), let b = stats(bg, around) else { return sub }
        let k = 0.5
        func ratio(_ b: Double, _ a: Double) -> Double { min(1.3, max(0.7, b / max(a, 0.05))) }
        let gain = SIMD3(1 + k * (ratio(b.sd.x, s.sd.x) - 1), 1 + k * (ratio(b.sd.y, s.sd.y) - 1), 1 + k * (ratio(b.sd.z, s.sd.z) - 1))
        let target = s.mean + k * (b.mean - s.mean)
        let bias = target - gain * s.mean
        // CIColorMatrix works on un-premultiplied colour, so see-through areas stay see-through.
        return sub.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: gain.x, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: gain.y, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: gain.z, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: bias.x, y: bias.y, z: bias.z, w: 0)])
    }
}

// MARK: - Collage

public struct CollageStyle: Equatable, Sendable {
    public var size = CGSize(width: 1080, height: 1350)
    public var spacing: Double = 0.012           // fraction of the shorter side
    public var cornerRadius: Double = 0.0        // fraction of a cell's shorter side
    public var background = SIMD3<Double>(1, 1, 1)
    public var caption = ""
    public var captionAtTop = false
    public var captionColor = SIMD3<Double>(0.1, 0.1, 0.1)
    public var layout = 0                         // which arrangement for this photo count
    public init() {}
}

public enum Collage {
    /// Arrangements (normalized rects, top-left origin) for `n` photos; several to choose from.
    public static func layouts(for n: Int) -> [[CGRect]] {
        func grid(_ cols: Int, _ rows: Int) -> [CGRect] {
            (0..<(cols * rows)).map { i in CGRect(x: Double(i % cols) / Double(cols), y: Double(i / cols) / Double(rows), width: 1 / Double(cols), height: 1 / Double(rows)) }
        }
        switch n {
        case 1: return [[CGRect(x: 0, y: 0, width: 1, height: 1)]]
        case 2: return [grid(2, 1), grid(1, 2)]
        case 3: return [[CGRect(x: 0, y: 0, width: 1, height: 0.6), CGRect(x: 0, y: 0.6, width: 0.5, height: 0.4), CGRect(x: 0.5, y: 0.6, width: 0.5, height: 0.4)],
                        [CGRect(x: 0, y: 0, width: 0.6, height: 1), CGRect(x: 0.6, y: 0, width: 0.4, height: 0.5), CGRect(x: 0.6, y: 0.5, width: 0.4, height: 0.5)],
                        grid(3, 1), grid(1, 3)]
        case 4: return [grid(2, 2),
                        [CGRect(x: 0, y: 0, width: 1, height: 0.62)] + (0..<3).map { CGRect(x: Double($0) / 3, y: 0.62, width: 1.0 / 3, height: 0.38) },
                        [CGRect(x: 0, y: 0, width: 0.62, height: 1)] + (0..<3).map { CGRect(x: 0.62, y: Double($0) / 3, width: 0.38, height: 1.0 / 3) }]
        case 5: return [[CGRect(x: 0, y: 0, width: 0.5, height: 0.5), CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)] + (0..<3).map { CGRect(x: Double($0) / 3, y: 0.5, width: 1.0 / 3, height: 0.5) },
                        [CGRect(x: 0, y: 0, width: 1, height: 0.5)] + grid(2, 2).map { CGRect(x: $0.minX, y: 0.5 + $0.minY / 2, width: $0.width, height: $0.height / 2) }]
        case 6: return [grid(2, 3), grid(3, 2)]
        case 7, 8: return [grid(2, (n + 1) / 2).prefix(n).map { $0 }, grid(4, 2).prefix(n).map { $0 }]
        default:
            let cols = Int(Double(n).squareRoot().rounded(.up)), rows = (n + cols - 1) / cols
            return [Array(grid(cols, rows).prefix(n))]
        }
    }

    /// Draws the collage. Each photo fills its cell, cropped around its main subject.
    public static func render(_ photos: [CGImage], style: CollageStyle) -> CGImage? {
        let W = Int(style.size.width), H = Int(style.size.height)
        guard !photos.isEmpty, let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: style.background.x, green: style.background.y, blue: style.background.z, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.interpolationQuality = .high
        let gap = CGFloat(style.spacing) * CGFloat(min(W, H))
        let captionH: CGFloat = style.caption.isEmpty ? 0 : CGFloat(H) * 0.1
        let area = CGRect(x: 0, y: style.captionAtTop ? 0 : captionH, width: CGFloat(W), height: CGFloat(H) - captionH)  // bottom-left origin
        let all = layouts(for: photos.count)
        let cells = all[min(style.layout, all.count - 1)]
        for (img, r) in zip(photos, cells) {
            // Cell in bottom-left coordinates, with gaps.
            let cell = CGRect(x: area.minX + r.minX * area.width, y: area.minY + (1 - r.maxY) * area.height,
                              width: r.width * area.width, height: r.height * area.height).insetBy(dx: gap / 2, dy: gap / 2)
                .offsetBy(dx: 0, dy: 0)
            let crop = SubjectTools.smartCrop(img, aspect: Double(cell.width / cell.height))
            let src = CGRect(x: crop[0] * Double(img.width), y: crop[1] * Double(img.height),
                             width: crop[2] * Double(img.width), height: crop[3] * Double(img.height)).integral
            guard let part = img.cropping(to: src) else { continue }
            ctx.saveGState()
            let radius = CGFloat(style.cornerRadius) * min(cell.width, cell.height)
            ctx.addPath(CGPath(roundedRect: cell, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.clip()
            ctx.draw(part, in: cell)
            ctx.restoreGState()
        }
        if !style.caption.isEmpty {
            let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, captionH * 0.42, nil)
            let color = CGColor(red: style.captionColor.x, green: style.captionColor.y, blue: style.captionColor.z, alpha: 1)
            let attr = NSAttributedString(string: style.caption, attributes: [kCTFontAttributeName as NSAttributedString.Key: font,
                                                                               kCTForegroundColorAttributeName as NSAttributedString.Key: color])
            let line = CTLineCreateWithAttributedString(attr)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            let y = style.captionAtTop ? CGFloat(H) - captionH / 2 - bounds.height / 2 : captionH / 2 - bounds.height / 2
            ctx.textPosition = CGPoint(x: (CGFloat(W) - bounds.width) / 2 - bounds.minX, y: y - bounds.minY)
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage()
    }
}
