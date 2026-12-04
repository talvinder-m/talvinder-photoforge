import Foundation
import CoreGraphics
import CoreImage
import CoreText

/// Posters and wallpapers from a photo: smart framing, a look, and real text.
public struct PosterStyle: Equatable, Sendable {
    public enum Template: String, CaseIterable, Sendable {
        case classic = "Classic", band = "Bottom Band", magazine = "Magazine", minimal = "Minimal", framed = "Framed", none = "Photo Only"
    }
    public enum Look: String, CaseIterable, Sendable {
        case natural = "Natural", vivid = "Vivid", film = "Film", mono = "Black & White", dreamy = "Dreamy", dramatic = "Dramatic"
    }
    public enum Font: String, CaseIterable, Sendable {
        case modern = "Modern", serif = "Serif", rounded = "Rounded", bold = "Bold", script = "Script"
        var postScript: (title: String, body: String) {
            switch self {
            case .modern: ("HelveticaNeue-Bold", "HelveticaNeue")
            case .serif: ("Georgia-Bold", "Georgia")
            case .rounded: ("AvenirNext-DemiBold", "AvenirNext-Regular")
            case .bold: ("Futura-CondensedExtraBold", "Futura-Medium")
            case .script: ("SnellRoundhand-Black", "Optima-Regular")
            }
        }
    }
    public var size = CGSize(width: 2480, height: 3508)
    public var template = Template.classic
    public var look = Look.vivid
    public var font = Font.modern
    public var title = ""
    public var subtitle = ""
    public var footer = ""
    public var textColor: SIMD3<Double>? = nil      // nil = automatic (white or black for contrast)
    public var accent = SIMD3<Double>(0.95, 0.75, 0.2)
    public var enhance = true
    public init() {}
}

public enum Poster {
    /// Applies the look (Core Image only, works on every Mac).
    public static func applyLook(_ img: CIImage, _ look: PosterStyle.Look, enhance: Bool) -> CIImage {
        var i = enhance ? SubjectTools.autoEnhance(img) : img
        switch look {
        case .natural: break
        case .vivid: i = i.applyingFilter("CIVibrance", parameters: ["inputAmount": 0.6]).applyingFilter("CIColorControls", parameters: ["inputContrast": 1.08])
        case .film:
            i = i.applyingFilter("CIColorControls", parameters: ["inputSaturation": 0.8, "inputContrast": 0.95])
                .applyingFilter("CITemperatureAndTint", parameters: ["inputNeutral": CIVector(x: 6500, y: 0), "inputTargetNeutral": CIVector(x: 5600, y: 8)])
                .applyingFilter("CIVignette", parameters: ["inputIntensity": 0.6, "inputRadius": 1.6])
        case .mono: i = i.applyingFilter("CIPhotoEffectNoir")
        case .dreamy:
            let glow = i.applyingGaussianBlur(sigma: Double(max(i.extent.width, i.extent.height)) / 120).cropped(to: i.extent)
            i = glow.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: i])
                .applyingFilter("CIColorControls", parameters: ["inputSaturation": 0.9, "inputBrightness": -0.04])
        case .dramatic:
            i = i.applyingFilter("CIColorControls", parameters: ["inputContrast": 1.25, "inputSaturation": 0.85])
                .applyingFilter("CIVignette", parameters: ["inputIntensity": 1.1, "inputRadius": 1.4])
        }
        return i.cropped(to: img.extent)
    }

    /// Draws the poster into `ctx` (any size; PDF contexts keep the text as real text).
    public static func draw(_ photo: CGImage, style: PosterStyle, in ctx: CGContext, size: CGSize) {
        let W = size.width, H = size.height
        let short = min(W, H)
        // Photo area depends on the template.
        var photoRect = CGRect(x: 0, y: 0, width: W, height: H)
        var bandColor: CGColor?
        switch style.template {
        case .framed:
            photoRect = CGRect(x: short * 0.06, y: H * 0.2, width: W - short * 0.12, height: H * 0.74)
            bandColor = CGColor(red: 0.97, green: 0.96, blue: 0.93, alpha: 1)
        case .band:
            photoRect = CGRect(x: 0, y: H * 0.22, width: W, height: H * 0.78)
            bandColor = CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1)
        default: break
        }
        if let bandColor { ctx.setFillColor(bandColor); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H)) }
        // Fill the photo area, framed around what draws the eye.
        let crop = SubjectTools.smartCrop(photo, aspect: Double(photoRect.width / photoRect.height))
        let src = CGRect(x: crop[0] * Double(photo.width), y: crop[1] * Double(photo.height),
                         width: crop[2] * Double(photo.width), height: crop[3] * Double(photo.height)).integral
        if let part = photo.cropping(to: src) {
            ctx.saveGState(); ctx.interpolationQuality = .high
            ctx.draw(part, in: photoRect)
            ctx.restoreGState()
        }
        let fonts = style.font.postScript
        // Where text goes, and on what.
        let darkText = CGColor(red: 0.08, green: 0.08, blue: 0.08, alpha: 1), lightText = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        func color(onDark: Bool) -> CGColor {
            if let c = style.textColor { return CGColor(red: c.x, green: c.y, blue: c.z, alpha: 1) }
            return onDark ? lightText : darkText
        }
        func text(_ s: String, font: String, size: CGFloat, color: CGColor, in rect: CGRect, align: CTTextAlignment = .center, tracking: CGFloat = 0) {
            guard !s.isEmpty else { return }
            var a = align
            let para = withUnsafeBytes(of: &a) { p in
                [CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: p.baseAddress!)]
            }
            let ps = CTParagraphStyleCreate(para, para.count)
            let f = CTFontCreateWithName(font as CFString, size, nil)
            let attr = NSAttributedString(string: s, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): f,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): ps,
                NSAttributedString.Key(kCTKernAttributeName as String): tracking])
            let fs = CTFramesetterCreateWithAttributedString(attr)
            // Shrink to fit.
            let fit = CTFramesetterSuggestFrameSizeWithConstraints(fs, CFRange(location: 0, length: 0), nil, CGSize(width: rect.width, height: .greatestFiniteMagnitude), nil)
            if fit.height > rect.height * 1.02 && size > 8 {
                text(s, font: font, size: size * 0.88, color: color, in: rect, align: align, tracking: tracking); return
            }
            let r = CGRect(x: rect.minX, y: rect.midY - fit.height / 2, width: rect.width, height: fit.height + 2)
            let frame = CTFramesetterCreateFrame(fs, CFRange(location: 0, length: 0), CGPath(rect: r, transform: nil), nil)
            CTFrameDraw(frame, ctx)
        }
        func shade(_ rect: CGRect, fromTop: Bool) {
            let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [CGColor(gray: 0, alpha: 0.62), CGColor(gray: 0, alpha: 0)] as CFArray, locations: [0, 1])!
            ctx.saveGState(); ctx.clip(to: rect)
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: fromTop ? rect.maxY : rect.minY), end: CGPoint(x: 0, y: fromTop ? rect.minY : rect.maxY), options: [])
            ctx.restoreGState()
        }
        let m = short * 0.07
        switch style.template {
        case .classic:
            if !style.title.isEmpty || !style.subtitle.isEmpty { shade(CGRect(x: 0, y: 0, width: W, height: H * 0.38), fromTop: false) }
            text(style.title.uppercased(), font: fonts.title, size: short * 0.11, color: color(onDark: true), in: CGRect(x: m, y: H * 0.12, width: W - 2 * m, height: H * 0.16), tracking: short * 0.004)
            text(style.subtitle, font: fonts.body, size: short * 0.045, color: color(onDark: true), in: CGRect(x: m, y: H * 0.06, width: W - 2 * m, height: H * 0.07))
            text(style.footer, font: fonts.body, size: short * 0.028, color: color(onDark: true), in: CGRect(x: m, y: H * 0.015, width: W - 2 * m, height: H * 0.04))
        case .band:
            text(style.title, font: fonts.title, size: short * 0.09, color: color(onDark: true), in: CGRect(x: m, y: H * 0.1, width: W - 2 * m, height: H * 0.1), align: .left)
            ctx.setFillColor(CGColor(red: style.accent.x, green: style.accent.y, blue: style.accent.z, alpha: 1))
            ctx.fill(CGRect(x: m, y: H * 0.095, width: short * 0.12, height: short * 0.008))
            text(style.subtitle, font: fonts.body, size: short * 0.04, color: color(onDark: true), in: CGRect(x: m, y: H * 0.035, width: W - 2 * m, height: H * 0.055), align: .left)
            text(style.footer, font: fonts.body, size: short * 0.026, color: color(onDark: true), in: CGRect(x: m, y: H * 0.005, width: W - 2 * m, height: H * 0.03), align: .right)
        case .magazine:
            if !style.title.isEmpty { shade(CGRect(x: 0, y: H * 0.7, width: W, height: H * 0.3), fromTop: true) }
            text(style.title.uppercased(), font: fonts.title, size: short * 0.16, color: color(onDark: true), in: CGRect(x: m * 0.6, y: H * 0.8, width: W - 1.2 * m, height: H * 0.17), tracking: -short * 0.002)
            if !style.subtitle.isEmpty { shade(CGRect(x: 0, y: 0, width: W, height: H * 0.22), fromTop: false) }
            text(style.subtitle, font: fonts.body, size: short * 0.05, color: color(onDark: true), in: CGRect(x: m, y: H * 0.06, width: W * 0.6, height: H * 0.12), align: .left)
            text(style.footer, font: fonts.body, size: short * 0.03, color: color(onDark: true), in: CGRect(x: W * 0.6, y: H * 0.06, width: W * 0.4 - m, height: H * 0.06), align: .right)
        case .minimal:
            text(style.title, font: fonts.body, size: short * 0.06, color: color(onDark: true), in: CGRect(x: m, y: H * 0.86, width: W - 2 * m, height: H * 0.1), tracking: short * 0.01)
            text(style.subtitle, font: fonts.body, size: short * 0.03, color: color(onDark: true), in: CGRect(x: m, y: H * 0.04, width: W - 2 * m, height: H * 0.05), tracking: short * 0.006)
        case .framed:
            text(style.title, font: fonts.title, size: short * 0.08, color: color(onDark: false), in: CGRect(x: m, y: H * 0.08, width: W - 2 * m, height: H * 0.1))
            text(style.subtitle, font: fonts.body, size: short * 0.035, color: color(onDark: false), in: CGRect(x: m, y: H * 0.035, width: W - 2 * m, height: H * 0.05))
            text(style.footer, font: fonts.body, size: short * 0.024, color: color(onDark: false), in: CGRect(x: m, y: H * 0.005, width: W - 2 * m, height: H * 0.03))
        case .none: break
        }
    }

    public static func render(_ photo: CGImage, style: PosterStyle) -> CGImage? {
        let W = Int(style.size.width), H = Int(style.size.height)
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        draw(photo, style: style, in: ctx, size: style.size)
        return ctx.makeImage()
    }

    /// A PDF with the text kept as real, selectable text.
    public static func pdf(_ photo: CGImage, style: PosterStyle, to url: URL) -> Bool {
        var box = CGRect(origin: .zero, size: style.size)
        // Points: A4-like sizes print at 300 dpi, others at 144.
        let dpi: CGFloat = style.size.width >= 2400 ? 300 : 144
        box.size = CGSize(width: style.size.width * 72 / dpi, height: style.size.height * 72 / dpi)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { return false }
        ctx.beginPDFPage(nil)
        draw(photo, style: style, in: ctx, size: box.size)
        ctx.endPDFPage()
        ctx.closePDF()
        return true
    }
}
