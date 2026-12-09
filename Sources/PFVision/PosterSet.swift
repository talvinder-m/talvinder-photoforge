import Foundation
import CoreGraphics
import CoreImage
import CoreText

// MARK: - Poster Set: one photo, three illustrated posters with real text
//
// Everything here is plain Core Graphics, Core Image and Vision: it works on every Mac (Intel too),
// needs no download, and never changes the original photo.

public enum PosterLook: String, CaseIterable, Identifiable, Sendable {
    case mural = "Street Mural", pop = "Pop Sticker", riso = "Riso Print"
    case comic = "Comic Pop Art", cityPop = "City Pop", cyber = "Cyber Neon", multiExposure = "Riso Multi-Exposure"
    case animeStill = "Anime End Screen", indie = "Riso Indie", character = "Cartoon Character"
    public var id: String { rawValue }
    public var blurb: String {
        switch self {
        case .mural: "Wall painting: bold outlines, spray-paint colours, brick wall"
        case .pop: "Sticker-cut pop art on a sunburst with a loud headline"
        case .riso: "Screen print: a few inks, halftone dots and a paper border"
        case .comic: "Comic book panel: Ben-Day dots, thick ink, burst title and speech bubble"
        case .cityPop: "80s Japanese city pop: striped sunset, palms, neon grid, retro anime colours"
        case .cyber: "Cyberpunk neon and vaporwave: glowing skyline, RGB glitch, scanlines"
        case .multiExposure: "Street-poster riso: two exposures overprinted in pink, teal and yellow"
        case .animeStill: "Anime film end screen: soft cel colours, bloom, light leak, letterbox and subtitles"
        case .indie: "Indie gig poster: two fluorescent inks, flat shapes, misprinted on paper"
        case .character: "Turns the face into a cartoon character: cel shading, big eyes, sparkles"
        }
    }
    /// The headline each style starts with (change it freely).
    public var defaultTitle: String {
        switch self {
        case .mural: "REST."
        case .pop: "DREAM FREE"
        case .riso: "SLOW DOWN"
        case .comic: "WOW!"
        case .cityPop: "MIDNIGHT DRIVE"
        case .cyber: "NEON DREAMS"
        case .multiExposure: "CITY LIGHTS"
        case .animeStill: "Thank you for watching"
        case .indie: "SUMMER TOUR"
        case .character: "HELLO!"
        }
    }
    /// Looks that move a little more when animated.
    public var lively: Bool { self == .character || self == .cyber || self == .cityPop }
    public var isExtra: Bool {
        switch self {
        case .mural, .pop, .riso: false
        default: true
        }
    }
}

public struct PosterSetText: Equatable, Sendable {
    public var title: String
    /// Words that stack up on a paint patch (one per line).
    public var side: String
    public var tagline: String
    public var signature: String
    public init(title: String = "REST.", side: String = "Breathe. Slow. Live. Free.",
                tagline: String = "No stress only peace", signature: String = "") {
        self.title = title; self.side = side; self.tagline = tagline; self.signature = signature
    }
    var sideLines: [String] {
        let words = side.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        guard words.count > 5 else { return words }
        // More than five words: pair them up.
        var out: [String] = []
        var i = 0
        while i < words.count { out.append(words[i..<min(i + 2, words.count)].joined(separator: " ")); i += 2 }
        return Array(out.prefix(6))
    }
    var taglineLines: [String] {
        let words = tagline.split(separator: " ").map(String.init)
        guard words.count > 2 else { return words }
        // Up to four short lines.
        let per = Int((Double(words.count) / 4).rounded(.up))
        var out: [String] = []
        var i = 0
        while i < words.count { out.append(words[i..<min(i + max(1, per), words.count)].joined(separator: " ")); i += max(1, per) }
        return out
    }
}

public enum PosterSet {
    public static let defaultSize = CGSize(width: 1280, height: 1920)

    // MARK: Public API

    /// The illustrated picture and its decorations, without any text.
    /// `seed` changes the details (brick colours, splatters) so a re-roll looks different.
    public static func art(_ photo: CGImage, look: PosterLook, size: CGSize, seed: UInt64, context: CIContext) -> CGImage? {
        let W = Int(size.width), H = Int(size.height)
        guard W >= 200, H >= 200 else { return nil }
        if look.isExtra { return extraArt(photo, look: look, size: size, seed: seed, context: context) }
        guard let cv = Canvas(w: W, h: H) else { return nil }
        var rng = RNG(seed: seed)
        let fw = CGFloat(W), fh = CGFloat(H)

        // 1. Crop around the subject (if there is one) and find its outline.
        let prepared = prepare(photo, W: W, H: H, wantSubject: look != .riso, context: context)
        let subjectMode = prepared.mask != nil

        // 2. Background.
        switch look {
        case .mural: muralBackground(cv.ctx, W: fw, H: fh, rng: &rng)
        case .pop: popBackground(cv.ctx, W: fw, H: fh, rng: &rng)
        case .riso: cv.ctx.setFillColor(RGB8(243, 232, 208).cg); cv.ctx.fill(CGRect(x: 0, y: 0, width: fw, height: fh))
        default: break
        }

        // 3. The illustrated photo.
        let spec = Self.spec(for: look)
        paint(cv, prepared: prepared, spec: spec, sticker: look == .pop, inset: look == .riso ? Int(fw * 0.035) : 0,
              bottomBand: look == .riso ? Int(fh * 0.185) : 0, seed: rng.next(), subjectMode: subjectMode)

        // 4. Decorations on top, and the patches the text sits on.
        switch look {
        case .mural: muralFront(cv.ctx, W: fw, H: fh, rng: &rng, subjectMode: subjectMode)
        case .pop: popFront(cv.ctx, W: fw, H: fh, rng: &rng)
        default: break
        }
        speckle(cv, seed: rng.next(), density: look == .riso ? 0.035 : 0.01, amount: look == .riso ? 34 : 26)
        return cv.image()
    }

    /// The text of a poster, as real text. Draws into any context of `size` (a PDF keeps it selectable).
    public static func drawText(_ text: PosterSetText, look: PosterLook, in ctx: CGContext, size: CGSize, seed: UInt64) {
        if look.isExtra { drawExtraText(text, look: look, in: ctx, size: size, seed: seed); return }
        let W = size.width, H = size.height
        var rng = RNG(seed: seed &+ 77)
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x * W, y: (1 - y - h) * H, width: w * W, height: h * H) }
        let white = RGB8(255, 255, 255).cg, black = RGB8(18, 14, 24).cg
        switch look {
        case .mural:
            let t = line(text.title.uppercased(), font: "Impact", rect: r(0.04, 0.035, 0.66, 0.17), ctx: ctx, fill: RGB8(247, 240, 222).cg,
                         stroke: black, strokeWidth: W * 0.007, shadow: RGB8(150, 30, 110).cg, shadowOffset: CGSize(width: W * 0.012, height: -W * 0.012),
                         angle: 0.07, slant: -0.12)
            drips(ctx, under: t, color: RGB8(247, 240, 222).cg, count: 7, rng: &rng, maxLength: H * 0.06)
            // Side slogan on a white paint patch.
            let lines = text.sideLines
            if !lines.isEmpty {
                let box = r(0.80, 0.34, 0.185, 0.2)
                let step = box.height / CGFloat(lines.count)
                for (i, l) in lines.enumerated() {
                    let rowRect = CGRect(x: box.minX, y: box.maxY - step * CGFloat(i + 1), width: box.width, height: step)
                    line(l.uppercased(), font: "MarkerFelt-Wide", rect: rowRect.insetBy(dx: W * 0.01, dy: step * 0.08), ctx: ctx,
                         fill: RGB8(60, 40, 150).cg, angle: 0.02)
                }
            }
            // Yellow tagline, stacked.
            let tl = text.taglineLines
            if !tl.isEmpty {
                let box = r(0.035, 0.66, 0.3, 0.26)
                let step = box.height / CGFloat(max(tl.count, 3))
                for (i, l) in tl.enumerated() {
                    let rowRect = CGRect(x: box.minX, y: box.maxY - step * CGFloat(i + 1), width: box.width, height: step)
                    line(l.uppercased(), font: "Impact", rect: rowRect, ctx: ctx, fill: RGB8(255, 200, 30).cg, stroke: black,
                         strokeWidth: W * 0.0045, angle: 0.13, slant: -0.1)
                }
            }
            if !text.signature.isEmpty {
                line(text.signature, font: "MarkerFelt-Wide", rect: r(0.68, 0.80, 0.28, 0.08), ctx: ctx, fill: black, stroke: white, strokeWidth: W * 0.003, angle: 0.08)
            }
        case .pop:
            let t = line(text.title.uppercased(), font: "Impact", rect: r(0.05, 0.03, 0.9, 0.2), ctx: ctx, fill: RGB8(255, 214, 10).cg,
                         stroke: black, strokeWidth: W * 0.01, shadow: RGB8(255, 45, 125).cg, shadowOffset: CGSize(width: W * 0.015, height: -W * 0.015),
                         angle: -0.05, slant: -0.08)
            _ = t
            let tl = text.tagline.uppercased()
            line(tl, font: "AvenirNextCondensed-Heavy", rect: r(0.08, 0.872, 0.84, 0.06), ctx: ctx, fill: black, angle: 0.0, tracking: W * 0.004)
            if !text.signature.isEmpty {
                line(text.signature, font: "MarkerFelt-Wide", rect: r(0.62, 0.95, 0.34, 0.04), ctx: ctx, fill: white, stroke: black, strokeWidth: W * 0.003)
            }
        case .riso:
            let ink = RGB8(58, 32, 66).cg, paper = RGB8(243, 232, 208).cg
            // A paper label for the slogan, so it reads on any picture; title and tagline sit on the paper below.
            let lines = text.sideLines
            if !lines.isEmpty {
                let label = r(0.07, 0.05, 0.86, 0.034)
                ctx.setFillColor(paper)
                ctx.fill(label)
                line(lines.joined(separator: "  ·  ").uppercased(), font: "AmericanTypewriter-Bold", rect: label.insetBy(dx: W * 0.012, dy: H * 0.006), ctx: ctx,
                     fill: ink, tracking: W * 0.002)
            }
            line(text.title.uppercased(), font: "Didot-Bold", rect: r(0.08, 0.835, 0.84, 0.08), ctx: ctx, fill: ink, tracking: W * 0.008)
            line(text.tagline, font: "AmericanTypewriter", rect: r(0.1, 0.926, 0.8, 0.028), ctx: ctx, fill: RGB8(190, 50, 70).cg, tracking: W * 0.003)
            if !text.signature.isEmpty {
                line(text.signature, font: "AmericanTypewriter", rect: r(0.64, 0.96, 0.28, 0.022), ctx: ctx, fill: ink)
            }
        default:
            break
        }
    }

    /// Art plus text as one picture.
    public static func render(_ photo: CGImage, look: PosterLook, text: PosterSetText, size: CGSize, seed: UInt64, context: CIContext) -> CGImage? {
        guard let a = art(photo, look: look, size: size, seed: seed, context: context) else { return nil }
        return compose(art: a, look: look, text: text, size: size, seed: seed)
    }

    public static func compose(art: CGImage, look: PosterLook, text: PosterSetText, size: CGSize, seed: UInt64) -> CGImage? {
        let W = Int(size.width), H = Int(size.height)
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(art, in: CGRect(x: 0, y: 0, width: W, height: H))
        drawText(text, look: look, in: ctx, size: size, seed: seed)
        return ctx.makeImage()
    }

    /// A PDF with the text kept as real, selectable text (about 8 × 12 inches for the default size).
    public static func pdf(art: CGImage, look: PosterLook, text: PosterSetText, size: CGSize, seed: UInt64, to url: URL) -> Bool {
        let k: CGFloat = 0.36
        var box = CGRect(x: 0, y: 0, width: size.width * k, height: size.height * k)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { return false }
        ctx.beginPDFPage(nil)
        ctx.interpolationQuality = .high
        ctx.draw(art, in: box)
        ctx.scaleBy(x: k, y: k)
        drawText(text, look: look, in: ctx, size: size, seed: seed)
        ctx.endPDFPage()
        ctx.closePDF()
        return true
    }

    /// A short loop: the photo is painted over by the poster, then the poster "boils" like hand-drawn animation.
    /// `frameCount` frames, to be played at about 12 per second.
    public static func animationFrames(photo: CGImage, poster: CGImage, width: Int, frameCount: Int, seed: UInt64, lively: Bool = false) -> [CGImage] {
        let aw = max(64, width / 2 * 2)
        let ah = max(64, Int((Double(aw) * Double(poster.height) / Double(poster.width)).rounded()) / 2 * 2)
        guard frameCount >= 6, let startCv = Canvas(w: aw, h: ah), let endCv = Canvas(w: aw, h: ah) else { return [] }
        // The photo, framed like the poster.
        let crop = SubjectTools.smartCrop(photo, aspect: Double(aw) / Double(ah))
        let src = CGRect(x: crop[0] * Double(photo.width), y: crop[1] * Double(photo.height),
                         width: crop[2] * Double(photo.width), height: crop[3] * Double(photo.height)).integral
        startCv.ctx.interpolationQuality = .high
        startCv.ctx.draw(photo.cropping(to: src) ?? photo, in: CGRect(x: 0, y: 0, width: aw, height: ah))
        endCv.ctx.interpolationQuality = .high
        endCv.ctx.draw(poster, in: CGRect(x: 0, y: 0, width: aw, height: ah))
        let n = aw * ah
        let s = startCv.p, e = endCv.p
        var frames: [CGImage] = []
        var rng = RNG(seed: seed &+ 5)
        let holdStart = max(2, frameCount / 10)
        let revealEnd = holdStart + max(4, frameCount * 5 / 10)
        let endImage = endCv.ctx.makeImage()
        for f in 0..<frameCount {
            guard let cv = Canvas(w: aw, h: ah) else { continue }
            if f < revealEnd {
                // Paint the poster over the photo: a noisy front sweeping from the bottom up.
                let t = f < holdStart ? 0 : Double(f - holdStart + 1) / Double(revealEnd - holdStart)
                let front = Float(t * 1.5 - 0.25)
                let o = cv.p
                for y in 0..<ah {
                    let yy = Float(ah - 1 - y) / Float(ah)
                    for x in 0..<aw {
                        let nz = hash2(x / 3, y / 3, seed)
                        let v = (front - (yy * 0.55 + nz * 0.45)) * 7
                        let a = min(1, max(0, v))
                        let i = (y * aw + x) * 4
                        for c in 0..<3 { o[i + c] = UInt8(max(0, min(255, Float(s[i + c]) + (Float(e[i + c]) - Float(s[i + c])) * a))) }
                        o[i + 3] = 255
                    }
                }
                _ = n
            } else if let endImage {
                // Hand-drawn "boil": a tiny different shake on every frame.
                cv.ctx.interpolationQuality = .high
                cv.ctx.saveGState()
                var dx = CGFloat(rng.range(-0.004, 0.004)) * CGFloat(aw), dy = CGFloat(rng.range(-0.004, 0.004)) * CGFloat(ah)
                var turn = CGFloat(rng.range(-0.003, 0.003))
                var z = 1.02 + CGFloat(rng.range(0, 0.01))
                if lively {
                    // The whole poster bobs and sways, like a character idling on screen.
                    let t = Double(f - revealEnd) / Double(max(1, frameCount - revealEnd)) * 4 * Double.pi
                    dy += CGFloat(sin(t)) * 0.012 * CGFloat(ah)
                    dx += CGFloat(sin(t * 0.5)) * 0.006 * CGFloat(aw)
                    turn += CGFloat(sin(t * 0.5)) * 0.014
                    z += 0.02 + CGFloat(sin(t + 1)) * 0.012
                }
                cv.ctx.translateBy(x: CGFloat(aw) / 2 + dx, y: CGFloat(ah) / 2 + dy)
                cv.ctx.rotate(by: turn)
                cv.ctx.scaleBy(x: z, y: z)
                cv.ctx.draw(endImage, in: CGRect(x: -CGFloat(aw) / 2, y: -CGFloat(ah) / 2, width: CGFloat(aw), height: CGFloat(ah)))
                cv.ctx.restoreGState()
            }
            if let img = cv.image() { frames.append(img) }
        }
        return frames
    }

    // MARK: Look settings

    struct Spec {
        var palette: [RGB8]
        var weights: [Double]
        var ink: RGB8
        var edgePercentile: Double
        var halftone: Float       // size of the dot pattern pushed into the tone bands (0 = flat colour)
        var grain: Float          // random print grain
        var cell: Float           // halftone dot spacing, px per 1600 of width
        var outline: Int          // px per 1600 of width
        var sticker: Int
    }

    static func spec(for look: PosterLook) -> Spec {
        switch look {
        case .mural:
            return Spec(palette: [RGB8(31, 18, 48), RGB8(96, 48, 152), RGB8(204, 32, 48), RGB8(234, 152, 58), RGB8(248, 228, 192)],
                        weights: [0.15, 0.2, 0.2, 0.29, 0.16], ink: RGB8(18, 12, 24), edgePercentile: 0.9, halftone: 0, grain: 0, cell: 8, outline: 7, sticker: 0)
        case .pop:
            return Spec(palette: [RGB8(20, 16, 52), RGB8(32, 76, 214), RGB8(255, 48, 126), RGB8(255, 208, 22), RGB8(255, 247, 232)],
                        weights: [0.14, 0.18, 0.24, 0.28, 0.16], ink: RGB8(16, 12, 40), edgePercentile: 0.9, halftone: 0, grain: 0, cell: 8, outline: 5, sticker: 15)
        case .comic:
            return Spec(palette: [RGB8(16, 14, 24), RGB8(30, 80, 200), RGB8(232, 40, 50), RGB8(255, 214, 30), RGB8(255, 245, 225)],
                        weights: [0.14, 0.16, 0.26, 0.26, 0.18], ink: RGB8(16, 14, 24), edgePercentile: 0.9, halftone: 0.3, grain: 0, cell: 9, outline: 0, sticker: 0)
        case .cityPop:
            return Spec(palette: [RGB8(48, 24, 102), RGB8(132, 70, 176), RGB8(255, 104, 170), RGB8(255, 178, 122), RGB8(255, 238, 210)],
                        weights: [0.14, 0.2, 0.26, 0.24, 0.16], ink: RGB8(44, 18, 80), edgePercentile: 0.93, halftone: 0, grain: 0, cell: 8, outline: 3, sticker: 0)
        case .cyber:
            return Spec(palette: [RGB8(6, 3, 20), RGB8(44, 14, 120), RGB8(255, 30, 170), RGB8(0, 235, 255), RGB8(236, 255, 255)],
                        weights: [0.2, 0.2, 0.24, 0.24, 0.12], ink: RGB8(0, 8, 30), edgePercentile: 0.93, halftone: 0, grain: 0, cell: 8, outline: 4, sticker: 0)
        case .animeStill:
            return Spec(palette: [RGB8(54, 58, 112), RGB8(108, 110, 174), RGB8(212, 150, 176), RGB8(248, 204, 178), RGB8(255, 242, 226)],
                        weights: [0.12, 0.2, 0.26, 0.26, 0.16], ink: RGB8(46, 38, 84), edgePercentile: 0.95, halftone: 0, grain: 0, cell: 8, outline: 0, sticker: 0)
        case .riso:
            return Spec(palette: [RGB8(58, 32, 66), RGB8(142, 42, 84), RGB8(214, 72, 62), RGB8(240, 162, 96), RGB8(248, 228, 196)],
                        weights: [0.12, 0.2, 0.24, 0.26, 0.18], ink: RGB8(58, 32, 66), edgePercentile: 0.965, halftone: 0.22, grain: 0.05, cell: 9, outline: 0, sticker: 0)
        default:
            return spec(for: .mural)
        }
    }

    // MARK: Cropping and the subject

    struct Prepared {
        var rgba: [UInt8]       // W×H×4, top row first
        var mask: [UInt8]?      // W×H, 255 = subject
        var crop: CGRect = .zero    // the part of the photo that was used (photo pixels, top-left origin)
        var target: CGRect = .zero  // where on the canvas that part sits (canvas pixels, top-left origin); .zero = all of it
    }

    /// `lift` moves the framing up by that share of its height, so the subject sits lower (room for a headline).
    static func prepare(_ photo: CGImage, W: Int, H: Int, wantSubject: Bool, context: CIContext, lift: Double = 0) -> Prepared {
        let pw = Double(photo.width), ph = Double(photo.height), aspect = Double(W) / Double(H)
        var crop = CGRect.zero
        var subjectMask: CIImage?
        if wantSubject, let m = SubjectTools.subjectMask(photo, timeout: 25)?.mask {
            // Box around the subject, from a small copy of the mask.
            let sw = 200, sh = max(20, Int(200 * ph / pw))
            if let small = grayBytes(m, rect: CGRect(x: 0, y: 0, width: pw, height: ph), width: sw, height: sh, context: context) {
                var minX = sw, minY = sh, maxX = -1, maxY = -1, count = 0
                for y in 0..<sh { for x in 0..<sw where small[y * sw + x] > 110 { minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y); count += 1 } }
                let cover = Double(count) / Double(sw * sh)
                if maxX > minX, maxY > minY, cover > 0.015 {
                    let bx = Double(minX) / Double(sw) * pw, by = Double(minY) / Double(sh) * ph
                    let bw = Double(maxX - minX + 1) / Double(sw) * pw, bh = Double(maxY - minY + 1) / Double(sh) * ph
                    var cw = max(bw * 1.1, bh * 1.1 * aspect), chh = cw / aspect
                    if cw > pw { cw = pw; chh = cw / aspect }
                    if chh > ph { chh = ph; cw = chh * aspect }
                    let cx = bx + bw / 2, cy = by + bh / 2
                    let x = min(max(cx - cw / 2, 0), pw - cw), y = min(max(cy - chh / 2 - lift * chh, 0), ph - chh)
                    crop = CGRect(x: x, y: y, width: cw, height: chh)
                    subjectMask = m
                }
            }
        }
        if crop == .zero {
            let c = SubjectTools.smartCrop(photo, aspect: aspect)
            crop = CGRect(x: c[0] * pw, y: c[1] * ph, width: c[2] * pw, height: c[3] * ph)
        }
        crop = crop.integral.intersection(CGRect(x: 0, y: 0, width: pw, height: ph))
        var rgba = [UInt8](repeating: 0, count: W * H * 4)
        if let cv = Canvas(w: W, h: H) {
            cv.ctx.interpolationQuality = .high
            cv.ctx.draw(photo.cropping(to: crop) ?? photo, in: CGRect(x: 0, y: 0, width: W, height: H))
            rgba = Array(UnsafeBufferPointer(start: cv.p, count: W * H * 4))
        }
        var mask: [UInt8]?
        if let m = subjectMask {
            // Core Image has the origin at the bottom-left.
            let ci = CGRect(x: crop.minX, y: ph - crop.maxY, width: crop.width, height: crop.height)
            if let bytes = grayBytes(m, rect: ci, width: W, height: H, context: context) {
                let on = bytes.reduce(0) { $0 + ($1 > 127 ? 1 : 0) }
                let cover = Double(on) / Double(W * H)
                if cover > 0.05 && cover < 0.92 { mask = bytes }
            }
        }
        return Prepared(rgba: rgba, mask: mask, crop: crop)
    }

    /// `rect` of a (single-channel) Core Image picture, scaled to width × height, as grey bytes (top row first).
    static func grayBytes(_ img: CIImage, rect: CGRect, width: Int, height: Int, context: CIContext) -> [UInt8]? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        let sx = CGFloat(width) / rect.width, sy = CGFloat(height) / rect.height
        let t = CGAffineTransform(translationX: -rect.minX, y: -rect.minY).concatenating(CGAffineTransform(scaleX: sx, y: sy))
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        let out = img.clampedToExtent().transformed(by: t).cropped(to: target)
        guard let cg = context.createCGImage(out, from: target) else { return nil }
        var px = [UInt8](repeating: 0, count: width * height)
        let ok: Bool = px.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(cg, in: target)
            return true
        }
        return ok ? px : nil
    }

    // MARK: The illustration itself (palette from tone, ink lines, outlines)

    static func paint(_ cv: Canvas, prepared: Prepared, spec: Spec, sticker: Bool, inset: Int, bottomBand: Int, seed: UInt64, subjectMode: Bool) {
        let W = cv.w, H = cv.h, n = W * H
        let scale = Float(W) / 1600
        var luma = [Float](repeating: 0, count: n)
        prepared.rgba.withUnsafeBufferPointer { b in
            for i in 0..<n { luma[i] = (0.299 * Float(b[i * 4]) + 0.587 * Float(b[i * 4 + 1]) + 0.114 * Float(b[i * 4 + 2])) / 255 }
        }
        let smooth = boxBlur(luma, w: W, h: H, radius: max(1, Int(6 * scale)), passes: 2)
        let fine = boxBlur(luma, w: W, h: H, radius: max(1, Int(2 * scale)), passes: 1)
        let mask = subjectMode ? prepared.mask : nil
        let m01: [Float] = mask.map { $0.map { $0 > 127 ? 1 : 0 } } ?? [Float](repeating: 1, count: n)

        // Tone bands with an equal share of the subject each (so every colour is used, whatever the exposure).
        var sample: [Float] = []
        sample.reserveCapacity(n / 6)
        var i = 0
        while i < n { if m01[i] > 0.5 { sample.append(smooth[i]) }; i += 7 }
        if sample.count < 16 { sample = [0, 0.25, 0.5, 0.75, 1] }
        sample.sort()
        var th: [Float] = []
        var acc = 0.0
        for k in 0..<(spec.palette.count - 1) {
            acc += spec.weights[k]
            th.append(sample[min(sample.count - 1, Int(acc * Double(sample.count - 1)))])
        }
        // Ink lines where the tone changes quickly.
        var mag = [Float](repeating: 0, count: n)
        if H > 2 && W > 2 {
            for y in 1..<(H - 1) {
                for x in 1..<(W - 1) {
                    let j = y * W + x
                    let gx = (fine[j - W + 1] + 2 * fine[j + 1] + fine[j + W + 1]) - (fine[j - W - 1] + 2 * fine[j - 1] + fine[j + W - 1])
                    let gy = (fine[j + W - 1] + 2 * fine[j + W] + fine[j + W + 1]) - (fine[j - W - 1] + 2 * fine[j - W] + fine[j - W + 1])
                    mag[j] = (gx * gx + gy * gy).squareRoot()
                }
            }
        }
        var ms: [Float] = []
        i = 0
        while i < n { if m01[i] > 0.5 { ms.append(mag[i]) }; i += 11 }
        ms.sort()
        let thr = max(0.05, ms.isEmpty ? 0.2 : ms[min(ms.count - 1, Int(spec.edgePercentile * Double(ms.count - 1)))])
        var line = [Float](repeating: 0, count: n)
        for j in 0..<n where mag[j] > thr { line[j] = 1 }
        let thick = max(1, Int(1.5 * scale))
        line = boxBlur(line, w: W, h: H, radius: thick, passes: 1).map { min(1, $0 * 2.2) }
        if spec.edgePercentile > 0.95 { for j in 0..<n { line[j] *= 0.8 } }

        // Subject coverage with soft edges, plus the outline and sticker rings around it.
        func cover(_ a: [Float]) -> [Float] { boxBlur(a, w: W, h: H, radius: 1, passes: 1).map { min(1, max(0, ($0 - 0.25) / 0.5)) } }
        func grow(_ a: [Float], _ d: Int) -> [Float] {
            boxBlur(a, w: W, h: H, radius: max(1, d * 2 / 3), passes: 3).map { $0 > 0.03 ? 1 : 0 }
        }
        let outlinePx = Int(Float(spec.outline) * scale), stickerPx = Int(Float(spec.sticker) * scale)
        let c0: [Float] = subjectMode ? cover(m01) : m01
        let c1: [Float] = subjectMode && outlinePx > 0 ? cover(grow(m01, outlinePx)) : []
        let c2: [Float] = subjectMode && sticker && stickerPx > 0 ? cover(grow(m01, outlinePx + stickerPx)) : []

        let p = cv.p
        let ink = spec.ink
        let pal = spec.palette
        let cell = max(2, spec.cell * scale)
        for y in 0..<H {
            for x in 0..<W {
                let j = y * W + x
                let o = j * 4
                if !subjectMode && (x < inset || y < inset || x >= W - inset || y >= H - max(inset, bottomBand)) { continue }
                var r = Float(p[o]), g = Float(p[o + 1]), b = Float(p[o + 2])
                if !c2.isEmpty, c2[j] > 0 {
                    let a = c2[j]; r += (255 - r) * a; g += (255 - g) * a; b += (255 - b) * a
                }
                if !c1.isEmpty, c1[j] > 0 {
                    let a = c1[j]; r += (Float(ink.r) - r) * a; g += (Float(ink.g) - g) * a; b += (Float(ink.b) - b) * a
                }
                if c0[j] > 0 {
                    var v = smooth[j]
                    if spec.halftone > 0 || spec.grain > 0 {
                        // Dots on a 45° grid, plus a little print grain.
                        let u = (Float(x) + Float(y)) * 0.70710678 / cell, w2 = (Float(x) - Float(y)) * 0.70710678 / cell
                        v += (cos(u * 6.2831853) + cos(w2 * 6.2831853)) * 0.25 * spec.halftone + (hash2(x / 2, y / 2, seed) - 0.5) * spec.grain
                    }
                    // A small margin, so a flat area that sits exactly on a threshold doesn't flicker between two colours.
                    var band = 0
                    while band < th.count && v >= th[band] + 0.004 { band += 1 }
                    let c = pal[band]
                    var cr = Float(c.r), cg = Float(c.g), cb = Float(c.b)
                    let l = line[j]
                    if l > 0 { cr += (Float(ink.r) - cr) * l; cg += (Float(ink.g) - cg) * l; cb += (Float(ink.b) - cb) * l }
                    let a = c0[j]
                    r += (cr - r) * a; g += (cg - g) * a; b += (cb - b) * a
                }
                p[o] = UInt8(max(0, min(255, r))); p[o + 1] = UInt8(max(0, min(255, g))); p[o + 2] = UInt8(max(0, min(255, b))); p[o + 3] = 255
            }
        }
    }

    /// Paint speckle (or print grain): a few pixels a bit lighter or darker.
    static func speckle(_ cv: Canvas, seed: UInt64, density: Float, amount: Float) {
        let W = cv.w, H = cv.h, p = cv.p
        for y in 0..<H {
            for x in 0..<W {
                let h = hash2(x, y, seed)
                guard h < density else { continue }
                let d = (h < density / 2 ? -1 : 1) * amount * (0.4 + 0.6 * hash2(y, x, seed &+ 9))
                let o = (y * W + x) * 4
                for c in 0..<3 { p[o + c] = UInt8(max(0, min(255, Float(p[o + c]) + d))) }
            }
        }
    }

    // MARK: Backgrounds and decorations

    static func muralBackground(_ ctx: CGContext, W: CGFloat, H: CGFloat, rng: inout RNG) {
        ctx.setFillColor(RGB8(34, 24, 38).cg)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        // Bricks.
        let bw = W / 7.5, bh = bw * 0.34
        var row = 0
        var y: CGFloat = -bh / 2
        while y < H {
            let off: CGFloat = row % 2 == 0 ? 0 : bw / 2
            var x = -bw + off
            while x < W {
                let j = CGFloat(rng.range(-0.08, 0.08))
                ctx.setFillColor(CGColor(red: 0.42 + j, green: 0.24 + j * 0.6, blue: 0.22 + j * 0.5, alpha: 1))
                ctx.fill(CGRect(x: x + 2, y: y + 2, width: bw - 4, height: bh - 4))
                x += bw
            }
            y += bh; row += 1
        }
        // Big sprayed colour.
        blob(ctx, CGPoint(x: 0.12 * W, y: 0.85 * H), 0.75 * W, RGB8(214, 36, 120), 0.85)
        blob(ctx, CGPoint(x: 0.85 * W, y: 0.55 * H), 0.95 * W, RGB8(112, 52, 176), 0.9)
        blob(ctx, CGPoint(x: 0.45 * W, y: 0.1 * H), 0.9 * W, RGB8(84, 40, 140), 0.9)
        blob(ctx, CGPoint(x: 0.1 * W, y: 0.4 * H), 0.5 * W, RGB8(240, 120, 50), 0.75)
        blob(ctx, CGPoint(x: 0.9 * W, y: 0.95 * H), 0.4 * W, RGB8(250, 200, 60), 0.6)
        splatter(ctx, W: W, H: H, rng: &rng, count: 300,
                 colors: [RGB8(214, 36, 120), RGB8(112, 52, 176), RGB8(240, 120, 50), RGB8(248, 228, 192), RGB8(255, 255, 255)])
        // A tilted strip of pattern on the left, with a big flower.
        ctx.saveGState()
        ctx.translateBy(x: 0.1 * W, y: 0.4 * H)
        ctx.rotate(by: -0.36)
        let sw = 0.11 * W, sl = 1.5 * H
        ctx.setFillColor(RGB8(250, 202, 66).cg)
        ctx.fill(CGRect(x: -sw / 2, y: -sl / 2, width: sw, height: sl))
        var k: CGFloat = -sl / 2 + sw * 0.5
        var alt = false
        while k < sl / 2 - sw * 0.5 {
            hexTarget(ctx, c: CGPoint(x: 0, y: k), r: sw * 0.42, a: alt ? RGB8(176, 28, 52) : RGB8(255, 255, 255), b: alt ? RGB8(255, 255, 255) : RGB8(176, 28, 52))
            k += sw * 0.92; alt.toggle()
        }
        ctx.restoreGState()
        flower(ctx, c: CGPoint(x: 0.24 * W, y: 0.47 * H), r: 0.14 * W, petals: 8, petal: RGB8(250, 244, 232), edge: RGB8(60, 30, 100),
               mid: RGB8(96, 48, 152), inner: RGB8(250, 190, 90))
        flower(ctx, c: CGPoint(x: 0.1 * W, y: 0.7 * H), r: 0.055 * W, petals: 6, petal: RGB8(214, 36, 120), edge: RGB8(250, 244, 232),
               mid: RGB8(250, 190, 90), inner: RGB8(60, 30, 100))
    }

    static func muralFront(_ ctx: CGContext, W: CGFloat, H: CGFloat, rng: inout RNG, subjectMode: Bool) {
        // White paint patch under the side slogan, and a heart.
        let patch = CGRect(x: 0.795 * W, y: (1 - 0.34 - 0.2) * H - 0.01 * H, width: 0.2 * W, height: 0.22 * H)
        ctx.saveGState()
        ctx.setFillColor(RGB8(250, 246, 236).cg)
        let path = CGPath(roundedRect: patch, cornerWidth: W * 0.01, cornerHeight: W * 0.01, transform: nil)
        ctx.addPath(path); ctx.fillPath()
        ctx.restoreGState()
        splatter(ctx, W: W, H: H, rng: &rng, count: 60, colors: [RGB8(250, 246, 236), RGB8(214, 36, 120), RGB8(255, 200, 30)])
        heart(ctx, c: CGPoint(x: 0.9 * W, y: 0.275 * H), size: W * 0.07, fill: RGB8(214, 36, 120), stroke: RGB8(250, 246, 236), lineWidth: W * 0.004)
        heart(ctx, c: CGPoint(x: 0.27 * W, y: 0.065 * H), size: W * 0.06, fill: RGB8(255, 200, 30), stroke: RGB8(18, 12, 24), lineWidth: W * 0.004)
        crown(ctx, c: CGPoint(x: 0.07 * W, y: 0.06 * H), size: W * 0.07, fill: RGB8(250, 202, 66), stroke: RGB8(18, 12, 24), lineWidth: W * 0.004)
    }

    static func popBackground(_ ctx: CGContext, W: CGFloat, H: CGFloat, rng: inout RNG) {
        ctx.setFillColor(RGB8(255, 64, 140).cg)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        // Sunburst.
        let centre = CGPoint(x: 0.5 * W, y: 0.46 * H)
        let rays = 30
        for k in 0..<rays where k % 2 == 0 {
            let a0 = CGFloat(k) / CGFloat(rays) * 2 * .pi, a1 = CGFloat(k + 1) / CGFloat(rays) * 2 * .pi
            let p = CGMutablePath()
            p.move(to: centre)
            p.addLine(to: CGPoint(x: centre.x + cos(a0) * 2 * H, y: centre.y + sin(a0) * 2 * H))
            p.addLine(to: CGPoint(x: centre.x + cos(a1) * 2 * H, y: centre.y + sin(a1) * 2 * H))
            p.closeSubpath()
            ctx.setFillColor(RGB8(255, 118, 172).cg)
            ctx.addPath(p); ctx.fillPath()
        }
        // Halftone dots fading from two corners.
        let step = W / 36
        var gy: CGFloat = 0
        while gy < H + step {
            var gx: CGFloat = 0
            while gx < W + step {
                let d1 = hypot(gx, gy - H) / (0.8 * W)                 // top-left corner
                let d2 = hypot(gx - W, gy) / (0.7 * W)                 // bottom-right corner
                let d = min(d1, d2)
                if d < 1 {
                    let radius = step * 0.52 * pow(1 - d, 1.3)
                    ctx.setFillColor(RGB8(255, 214, 10).cg)
                    ctx.fillEllipse(in: CGRect(x: gx - radius, y: gy - radius, width: radius * 2, height: radius * 2))
                }
                gx += step
            }
            gy += step
        }
        _ = rng.next()
    }

    static func popFront(_ ctx: CGContext, W: CGFloat, H: CGFloat, rng: inout RNG) {
        // Ribbon under the tagline.
        ctx.saveGState()
        ctx.setFillColor(RGB8(255, 255, 255).cg)
        ctx.setStrokeColor(RGB8(16, 12, 40).cg)
        ctx.setLineWidth(W * 0.006)
        let ribbon = CGRect(x: -0.02 * W, y: (1 - 0.86 - 0.08) * H, width: 1.04 * W, height: 0.08 * H)
        ctx.addRect(ribbon); ctx.drawPath(using: .fillStroke)
        ctx.restoreGState()
        // Stars and hearts around.
        let spots: [(CGFloat, CGFloat, CGFloat)] = [(0.1, 0.27, 0.06), (0.9, 0.3, 0.05), (0.88, 0.7, 0.07), (0.08, 0.62, 0.045)]
        for (i, s) in spots.enumerated() {
            let c = CGPoint(x: s.0 * W, y: (1 - s.1) * H)
            if i % 2 == 0 { star(ctx, c: c, r: s.2 * W, fill: RGB8(255, 255, 255), stroke: RGB8(16, 12, 40), lineWidth: W * 0.005) }
            else { heart(ctx, c: c, size: s.2 * W * 2, fill: RGB8(255, 214, 10), stroke: RGB8(16, 12, 40), lineWidth: W * 0.005) }
        }
        _ = rng.next()
    }

    static func blob(_ ctx: CGContext, _ c: CGPoint, _ r: CGFloat, _ color: RGB8, _ alpha: CGFloat) {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let comps: [CGFloat] = [CGFloat(color.r) / 255, CGFloat(color.g) / 255, CGFloat(color.b) / 255]
        let cols = [CGColor(red: comps[0], green: comps[1], blue: comps[2], alpha: alpha), CGColor(red: comps[0], green: comps[1], blue: comps[2], alpha: alpha * 0.9),
                    CGColor(red: comps[0], green: comps[1], blue: comps[2], alpha: 0)] as CFArray
        guard let g = CGGradient(colorsSpace: cs, colors: cols, locations: [0, 0.5, 1]) else { return }
        ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: r, options: [])
    }

    static func splatter(_ ctx: CGContext, W: CGFloat, H: CGFloat, rng: inout RNG, count: Int, colors: [RGB8]) {
        for _ in 0..<count {
            let x = CGFloat(rng.float()) * W, y = CGFloat(rng.float()) * H
            let rr = (2 + 14 * pow(CGFloat(rng.float()), 3)) * W / 1600
            ctx.setFillColor(colors[Int(rng.next() % UInt64(colors.count))].cg.copy(alpha: 0.85) ?? colors[0].cg)
            ctx.fillEllipse(in: CGRect(x: x - rr, y: y - rr, width: rr * 2, height: rr * 2))
        }
    }

    static func hexTarget(_ ctx: CGContext, c: CGPoint, r: CGFloat, a: RGB8, b: RGB8) {
        for (k, scale) in [CGFloat(1), 0.66, 0.34].enumerated() {
            let p = CGMutablePath()
            for i in 0..<6 {
                let ang = CGFloat(i) / 6 * 2 * .pi + .pi / 6
                let pt = CGPoint(x: c.x + cos(ang) * r * scale, y: c.y + sin(ang) * r * scale)
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            p.closeSubpath()
            ctx.setFillColor((k == 1 ? b : a).cg)
            ctx.addPath(p); ctx.fillPath()
        }
        ctx.setFillColor(RGB8(250, 202, 66).cg)
        ctx.fillEllipse(in: CGRect(x: c.x - r * 0.12, y: c.y - r * 0.12, width: r * 0.24, height: r * 0.24))
    }

    static func flower(_ ctx: CGContext, c: CGPoint, r: CGFloat, petals: Int, petal: RGB8, edge: RGB8, mid: RGB8, inner: RGB8) {
        for i in 0..<petals {
            let a = CGFloat(i) / CGFloat(petals) * 2 * .pi
            let pc = CGPoint(x: c.x + cos(a) * r * 0.6, y: c.y + sin(a) * r * 0.6)
            let pr = r * 0.4
            let rect = CGRect(x: pc.x - pr, y: pc.y - pr, width: pr * 2, height: pr * 2)
            ctx.setFillColor(petal.cg); ctx.fillEllipse(in: rect)
            ctx.setStrokeColor(edge.cg); ctx.setLineWidth(r * 0.05); ctx.strokeEllipse(in: rect)
        }
        let m = r * 0.34
        ctx.setFillColor(mid.cg); ctx.fillEllipse(in: CGRect(x: c.x - m, y: c.y - m, width: m * 2, height: m * 2))
        let q = r * 0.2
        ctx.setFillColor(inner.cg); ctx.fillEllipse(in: CGRect(x: c.x - q, y: c.y - q, width: q * 2, height: q * 2))
    }

    static func heart(_ ctx: CGContext, c: CGPoint, size: CGFloat, fill: RGB8, stroke: RGB8, lineWidth: CGFloat) {
        let p = CGMutablePath()
        let steps = 64
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
            let x = 16 * pow(sin(t), 3)
            let y = 13 * cos(t) - 5 * cos(2 * t) - 2 * cos(3 * t) - cos(4 * t)
            let pt = CGPoint(x: c.x + x / 34 * size, y: c.y + y / 34 * size)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        ctx.setFillColor(fill.cg); ctx.setStrokeColor(stroke.cg); ctx.setLineWidth(lineWidth); ctx.setLineJoin(.round)
        ctx.addPath(p); ctx.drawPath(using: .fillStroke)
    }

    static func crown(_ ctx: CGContext, c: CGPoint, size: CGFloat, fill: RGB8, stroke: RGB8, lineWidth: CGFloat) {
        let pts: [(CGFloat, CGFloat)] = [(-1, -0.5), (-1, 0.5), (-0.5, 0), (0, 0.8), (0.5, 0), (1, 0.5), (1, -0.5)]
        let p = CGMutablePath()
        for (i, q) in pts.enumerated() {
            let pt = CGPoint(x: c.x + q.0 * size * 0.5, y: c.y + q.1 * size * 0.5)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        ctx.setFillColor(fill.cg); ctx.setStrokeColor(stroke.cg); ctx.setLineWidth(lineWidth); ctx.setLineJoin(.round)
        ctx.addPath(p); ctx.drawPath(using: .fillStroke)
    }

    static func star(_ ctx: CGContext, c: CGPoint, r: CGFloat, fill: RGB8, stroke: RGB8, lineWidth: CGFloat) {
        let p = CGMutablePath()
        for i in 0..<10 {
            let ang = CGFloat(i) / 10 * 2 * .pi + .pi / 2
            let rr = i % 2 == 0 ? r : r * 0.42
            let pt = CGPoint(x: c.x + cos(ang) * rr, y: c.y + sin(ang) * rr)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        ctx.setFillColor(fill.cg); ctx.setStrokeColor(stroke.cg); ctx.setLineWidth(lineWidth); ctx.setLineJoin(.round)
        ctx.addPath(p); ctx.drawPath(using: .fillStroke)
    }

    /// Paint drips running down from the foot of a line of lettering.
    static func drips(_ ctx: CGContext, under box: CGRect, color: CGColor, count: Int, rng: inout RNG, maxLength: CGFloat) {
        guard box.width > 10 else { return }
        for _ in 0..<count {
            let x = box.minX + CGFloat(rng.float()) * box.width
            let w = max(4, box.height * (0.05 + 0.06 * CGFloat(rng.float())))
            let len = maxLength * (0.25 + 0.75 * CGFloat(rng.float()))
            let top = box.minY + w
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: x - w / 2, y: top - len, width: w, height: len))
            ctx.fillEllipse(in: CGRect(x: x - w * 0.62, y: top - len - w * 0.62, width: w * 1.24, height: w * 1.24))
        }
    }

    // MARK: Text

    /// One line of real text, shrunk to fit `rect`, centred, optionally outlined, shadowed, glowing, rotated and slanted.
    /// Only the final fill is text; outlines and shadows are drawn as shapes, so a PDF holds each word once.
    /// Returns the area the lettering covers (before rotation).
    @discardableResult
    static func line(_ s: String, font: String, rect: CGRect, ctx: CGContext, fill: CGColor, stroke: CGColor? = nil, strokeWidth: CGFloat = 0,
                     shadow: CGColor? = nil, shadowOffset: CGSize = .zero, angle: CGFloat = 0, slant: CGFloat = 0, tracking: CGFloat = 0,
                     glow: CGColor? = nil, glowBlur: CGFloat = 0) -> CGRect {
        guard !s.isEmpty, rect.width > 4, rect.height > 4 else { return .zero }
        func make(_ size: CGFloat) -> (line: CTLine, width: CGFloat, ascent: CGFloat, descent: CGFloat, cap: CGFloat) {
            let f = CTFontCreateWithName(font as CFString, size, nil)
            let attr = NSAttributedString(string: s, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): f,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                NSAttributedString.Key(kCTKernAttributeName as String): tracking])
            let l = CTLineCreateWithAttributedString(attr)
            var a: CGFloat = 0, d: CGFloat = 0, g: CGFloat = 0
            let w = CGFloat(CTLineGetTypographicBounds(l, &a, &d, &g))
            return (l, w, a, d, CTFontGetCapHeight(f))
        }
        let probe = make(100)
        let usableW = rect.width - strokeWidth * 2, usableH = rect.height - strokeWidth * 2
        let fit = min(usableW / max(1, probe.width), usableH / max(1, probe.ascent + probe.descent)) * 100
        let m = make(max(6, fit))
        ctx.saveGState()
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.rotate(by: angle)
        if slant != 0 { ctx.concatenate(CGAffineTransform(a: 1, b: 0, c: slant, d: 1, tx: 0, ty: 0)) }
        let pos = CGPoint(x: -m.width / 2, y: -m.cap / 2)
        // The letters as a shape.
        let shape = CGMutablePath()
        for run in CTLineGetGlyphRuns(m.line) as! [CTRun] {
            let n = CTRunGetGlyphCount(run)
            guard n > 0 else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: n)
            var positions = [CGPoint](repeating: .zero, count: n)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
            let attrs = CTRunGetAttributes(run) as NSDictionary
            guard let f = attrs[kCTFontAttributeName as String] else { continue }
            let runFont = f as! CTFont
            for i in 0..<n {
                if let g = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) {
                    shape.addPath(g, transform: CGAffineTransform(translationX: positions[i].x + pos.x, y: positions[i].y + pos.y))
                }
            }
        }
        func shapePass(fill color: CGColor?, stroke strokeColor: CGColor?, width: CGFloat) {
            ctx.setLineJoin(.round); ctx.setLineCap(.round)
            if let strokeColor, width > 0 {
                ctx.setStrokeColor(strokeColor); ctx.setLineWidth(width)
                ctx.addPath(shape); ctx.strokePath()
            }
            if let color { ctx.setFillColor(color); ctx.addPath(shape); ctx.fillPath() }
        }
        if let shadow {
            ctx.saveGState()
            ctx.translateBy(x: shadowOffset.width, y: shadowOffset.height)
            shapePass(fill: shadow, stroke: strokeWidth > 0 ? shadow : nil, width: strokeWidth * 2)
            ctx.restoreGState()
        }
        if let stroke, strokeWidth > 0 { shapePass(fill: nil, stroke: stroke, width: strokeWidth * 2) }
        if let glow, glowBlur > 0 {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: glowBlur, color: glow)
            shapePass(fill: fill, stroke: nil, width: 0)
            shapePass(fill: fill, stroke: nil, width: 0)
            ctx.restoreGState()
        }
        // The text itself.
        ctx.setTextDrawingMode(.fill)
        ctx.setFillColor(fill)
        ctx.textPosition = pos
        CTLineDraw(m.line, ctx)
        ctx.restoreGState()
        return CGRect(x: rect.midX - m.width / 2, y: rect.midY - m.cap / 2, width: m.width, height: m.cap)
    }

    // MARK: Small tools

    @inline(__always) static func hash2(_ x: Int, _ y: Int, _ seed: UInt64) -> Float {
        var v = (UInt64(truncatingIfNeeded: x) &* 0x9E3779B185EBCA87) ^ (UInt64(truncatingIfNeeded: y) &* 0xC2B2AE3D27D4EB4F) ^ seed
        v ^= v >> 33
        v = v &* 0xff51afd7ed558ccd
        v ^= v >> 33
        return Float(v & 0xFFFFFF) / Float(0x1000000)
    }

    /// Separable box blur (several passes approximate a Gaussian). Edges repeat.
    static func boxBlur(_ src: [Float], w: Int, h: Int, radius r: Int, passes: Int) -> [Float] {
        guard r > 0, w > 1, h > 1 else { return src }
        var a = src
        var tmp = [Float](repeating: 0, count: src.count)
        let inv = 1 / Float(2 * r + 1)
        for _ in 0..<passes {
            for y in 0..<h {
                let row = y * w
                var sum: Float = 0
                for i in -r...r { sum += a[row + min(max(i, 0), w - 1)] }
                for x in 0..<w {
                    tmp[row + x] = sum * inv
                    let add = min(x + r + 1, w - 1), sub = max(x - r, 0)
                    sum += a[row + add] - a[row + sub]
                }
            }
            for x in 0..<w {
                var sum: Float = 0
                for i in -r...r { sum += tmp[min(max(i, 0), h - 1) * w + x] }
                for y in 0..<h {
                    a[y * w + x] = sum * inv
                    let add = min(y + r + 1, h - 1), sub = max(y - r, 0)
                    sum += tmp[add * w + x] - tmp[sub * w + x]
                }
            }
        }
        return a
    }
}

// MARK: - Support types

struct RGB8 {
    var r: UInt8, g: UInt8, b: UInt8
    init(_ r: Int, _ g: Int, _ b: Int) { self.r = UInt8(clamping: r); self.g = UInt8(clamping: g); self.b = UInt8(clamping: b) }
    var cg: CGColor { CGColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1) }
}

struct RNG {
    var s: UInt64
    init(seed: UInt64) { s = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        s = s &+ 0x9E3779B97F4A7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func float() -> Double { Double(next() >> 11) / 9007199254740992.0 }
    mutating func range(_ a: Double, _ b: Double) -> Double { a + (b - a) * float() }
}

/// An RGBA bitmap we can both draw into and read pixels from (top row first in memory).
final class Canvas {
    let w: Int, h: Int
    let ctx: CGContext
    let p: UnsafeMutablePointer<UInt8>
    init?(w: Int, h: Int) {
        guard w > 0, h > 0,
              let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let d = c.data else { return nil }
        self.w = w; self.h = h; ctx = c; p = d.assumingMemoryBound(to: UInt8.self)
    }
    func image() -> CGImage? { ctx.makeImage() }
}
