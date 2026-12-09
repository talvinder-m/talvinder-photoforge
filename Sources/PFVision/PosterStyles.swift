import Foundation
import CoreGraphics
import CoreImage
import CoreText

// More looks for Poster Set: comic, city pop, cyber neon, anime end screen (scenes drawn with shapes),
// and the print-style ones in PosterInkStyles.swift. Nothing here needs a model or the network.

extension PosterSet {
    // MARK: Shared small tools

    /// The first of these fonts that is installed, so a missing font never changes the look by surprise.
    static func pick(_ names: [String]) -> String {
        for n in names {
            let f = CTFontCreateWithName(n as CFString, 12, nil)
            if (CTFontCopyPostScriptName(f) as String).lowercased() == n.lowercased() { return n }
        }
        return names.last ?? "Helvetica-Bold"
    }

    /// A rectangle given as fractions of the poster, measured from the top-left.
    static func box(_ W: CGFloat, _ H: CGFloat, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: x * W, y: (1 - y - h) * H, width: w * W, height: h * H)
    }

    static func rf(_ rng: inout RNG, _ a: Double, _ b: Double) -> CGFloat { CGFloat(rng.range(a, b)) }

    static func lumaOf(_ rgba: [UInt8], count n: Int) -> [Float] {
        var out = [Float](repeating: 0, count: n)
        rgba.withUnsafeBufferPointer { b in
            for i in 0..<n { out[i] = (0.299 * Float(b[i * 4]) + 0.587 * Float(b[i * 4 + 1]) + 0.114 * Float(b[i * 4 + 2])) / 255 }
        }
        return out
    }

    static func percentile(_ a: [Float], _ q: Double) -> Float {
        guard !a.isEmpty else { return 0 }
        var s: [Float] = []
        s.reserveCapacity(a.count / 7 + 1)
        var i = 0
        while i < a.count { s.append(a[i]); i += 7 }
        s.sort()
        return s[min(s.count - 1, max(0, Int(q * Double(s.count - 1))))]
    }

    static func bilinear(_ a: [Float], _ w: Int, _ h: Int, _ x: Float, _ y: Float) -> Float {
        let fx = min(max(x, 0), Float(w - 1)), fy = min(max(y, 0), Float(h - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(w - 1, x0 + 1), y1 = min(h - 1, y0 + 1)
        let tx = fx - Float(x0), ty = fy - Float(y0)
        let top = a[y0 * w + x0] * (1 - tx) + a[y0 * w + x1] * tx
        let bot = a[y1 * w + x0] * (1 - tx) + a[y1 * w + x1] * tx
        return top * (1 - ty) + bot * ty
    }

    /// A dot pattern: 1 at the centre of a dot, 0 between dots, on a grid turned by some degrees.
    struct DotGrid {
        let ca: Float, sa: Float, cell: Float
        init(degrees: Float, cell: Float) {
            let a = degrees * Float.pi / 180
            ca = cos(a); sa = sin(a); self.cell = max(2, cell)
        }
        @inline(__always) func at(_ x: Int, _ y: Int) -> Float {
            let fx = Float(x), fy = Float(y)
            let u = (fx * ca + fy * sa) / cell, v = (-fx * sa + fy * ca) / cell
            return 0.5 + 0.25 * (cos(u * 6.2831853) + cos(v * 6.2831853))
        }
    }

    @inline(__always) static func smooth01(_ x: Float) -> Float { let t = min(1, max(0, x)); return t * t * (3 - 2 * t) }
    @inline(__always) static func clamp01(_ x: Float) -> Float { min(1, max(0, x)) }
    @inline(__always) static func store(_ p: UnsafeMutablePointer<UInt8>, _ o: Int, _ r: Float, _ g: Float, _ b: Float) {
        p[o] = UInt8(max(0, min(255, r))); p[o + 1] = UInt8(max(0, min(255, g))); p[o + 2] = UInt8(max(0, min(255, b))); p[o + 3] = 255
    }

    static func softCover(_ m: [Float], W: Int, H: Int) -> [Float] {
        boxBlur(m, w: W, h: H, radius: 1, passes: 1).map { min(1, max(0, ($0 - 0.25) / 0.5)) }
    }
    static func dilate(_ m: [Float], W: Int, H: Int, px: Int) -> [Float] {
        boxBlur(m, w: W, h: H, radius: max(1, px * 2 / 3), passes: 3).map { $0 > 0.03 ? 1 : 0 }
    }

    static func maskFloats(_ m: [UInt8]?, count n: Int) -> [Float] {
        guard let m else { return [Float](repeating: 1, count: n) }
        var out = [Float](repeating: 0, count: n)
        for i in 0..<min(n, m.count) where m[i] > 127 { out[i] = 1 }
        return out
    }

    // MARK: The looks

    static func extraArt(_ photo: CGImage, look: PosterLook, size: CGSize, seed: UInt64, context: CIContext) -> CGImage? {
        let W = Int(size.width), H = Int(size.height)
        guard let cv = Canvas(w: W, h: H) else { return nil }
        var rng = RNG(seed: seed)
        // The picture sits a little lower so the headline has room above it.
        let lift: Double = look == .multiExposure ? 0 : (look == .character ? 0.03 : 0.05)
        var prepared = prepare(photo, W: W, H: H, wantSubject: true, context: context, lift: lift)
        // No separate subject (a landscape, an object): show the photo in a rounded window so the scene around it is still visible.
        // The same when the "subject" fills most of the frame anyway (a tight portrait): the scene would never show.
        var coverage = 0.0
        if let m = prepared.mask { coverage = Double(m.reduce(0) { $0 + ($1 > 127 ? 1 : 0) }) / Double(max(1, m.count)) }
        if prepared.mask == nil || coverage > 0.6, look != .multiExposure, look != .indie, let w = windowPrepared(photo, W: W, H: H) { prepared = w }
        let subjectMode = prepared.mask != nil
        switch look {
        case .comic: comicArt(cv, prepared, subjectMode, &rng)
        case .cityPop: cityPopArt(cv, prepared, subjectMode, &rng)
        case .cyber: cyberArt(cv, prepared, subjectMode, &rng)
        case .animeStill: animeStillArt(cv, prepared, subjectMode, &rng)
        case .multiExposure: multiExposureArt(cv, prepared, &rng)
        case .indie: indieArt(cv, prepared, &rng)
        case .character: characterArt(cv, prepared, photo: photo, subjectMode: subjectMode, rng: &rng)
        default: break
        }
        return cv.image()
    }

    /// The photo fitted into a rounded window in the middle of the poster, with a matching mask.
    static func windowPrepared(_ photo: CGImage, W: Int, H: Int) -> Prepared? {
        let target = CGRect(x: 0.09 * Double(W), y: 0.19 * Double(H), width: 0.82 * Double(W), height: 0.6 * Double(H)).integral
        let pw = Double(photo.width), ph = Double(photo.height)
        let c = SubjectTools.smartCrop(photo, aspect: Double(target.width / target.height))
        let crop = CGRect(x: c[0] * pw, y: c[1] * ph, width: c[2] * pw, height: c[3] * ph).integral.intersection(CGRect(x: 0, y: 0, width: pw, height: ph))
        guard crop.width > 1, crop.height > 1, let cv = Canvas(w: W, h: H) else { return nil }
        cv.ctx.interpolationQuality = .high
        cv.ctx.draw(photo.cropping(to: crop) ?? photo, in: CGRect(x: target.minX, y: CGFloat(H) - target.maxY, width: target.width, height: target.height))
        let rgba = Array(UnsafeBufferPointer(start: cv.p, count: W * H * 4))
        var mask = [UInt8](repeating: 0, count: W * H)
        let r = 0.16 * Double(W), cx = Double(target.midX), cy = Double(target.midY), hw = Double(target.width) / 2, hh = Double(target.height) / 2
        for y in max(0, Int(target.minY))..<min(H, Int(target.maxY)) {
            for x in max(0, Int(target.minX))..<min(W, Int(target.maxX)) {
                let dx = max(abs(Double(x) + 0.5 - cx) - (hw - r), 0), dy = max(abs(Double(y) + 0.5 - cy) - (hh - r), 0)
                if dx * dx + dy * dy <= r * r { mask[y * W + x] = 255 }
            }
        }
        return Prepared(rgba: rgba, mask: mask, crop: crop, target: target)
    }

    // MARK: Drawing tools

    /// A top-to-bottom gradient laid out over `rect`; `clip` (default `rect`) says where it is actually painted.
    static func linearGradient(_ ctx: CGContext, rect: CGRect, clip: CGRect? = nil, stops: [(CGFloat, RGB8)]) {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let cols: [CGColor] = stops.map { $0.1.cg }
        let locs: [CGFloat] = stops.map { $0.0 }
        guard let g = CGGradient(colorsSpace: cs, colors: cols as CFArray, locations: locs) else { return }
        ctx.saveGState()
        ctx.clip(to: clip ?? rect)
        ctx.drawLinearGradient(g, start: CGPoint(x: rect.midX, y: rect.maxY), end: CGPoint(x: rect.midX, y: rect.minY),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }

    /// Fill with an outline (outside the shape, `lineWidth` thick) and an optional offset shadow.
    static func shape(_ ctx: CGContext, _ path: CGPath, fill: CGColor, stroke: CGColor?, lineWidth: CGFloat,
                      shadow: CGColor? = nil, shadowOffset: CGSize = .zero) {
        ctx.saveGState()
        ctx.setLineJoin(.round)
        if let shadow {
            ctx.translateBy(x: shadowOffset.width, y: shadowOffset.height)
            ctx.setFillColor(shadow); ctx.addPath(path); ctx.fillPath()
            if lineWidth > 0 {
                ctx.setStrokeColor(shadow); ctx.setLineWidth(lineWidth * 2)
                ctx.addPath(path); ctx.strokePath()
            }
            ctx.translateBy(x: -shadowOffset.width, y: -shadowOffset.height)
        }
        if let stroke, lineWidth > 0 {
            ctx.setStrokeColor(stroke); ctx.setLineWidth(lineWidth * 2)
            ctx.addPath(path); ctx.strokePath()
        }
        ctx.setFillColor(fill); ctx.addPath(path); ctx.fillPath()
        ctx.restoreGState()
    }

    static func burstPath(c: CGPoint, rx: CGFloat, ry: CGFloat, spikes: Int, inner: CGFloat, rng: inout RNG) -> CGPath {
        let p = CGMutablePath()
        let count = spikes * 2
        for i in 0..<count {
            let a = CGFloat(i) / CGFloat(count) * 2 * CGFloat.pi
            let k: CGFloat = i % 2 == 0 ? rf(&rng, 0.93, 1.07) : inner * rf(&rng, 0.93, 1.05)
            let pt = CGPoint(x: c.x + cos(a) * rx * k, y: c.y + sin(a) * ry * k)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }

    /// A four-pointed twinkle.
    static func sparkle(_ ctx: CGContext, c: CGPoint, r: CGFloat, fill: CGColor, stroke: CGColor? = nil, lineWidth: CGFloat = 0) {
        let p = CGMutablePath()
        for i in 0..<8 {
            let a = CGFloat(i) / 8 * 2 * CGFloat.pi - CGFloat.pi / 2
            let rr = i % 2 == 0 ? r : r * 0.26
            let pt = CGPoint(x: c.x + cos(a) * rr, y: c.y + sin(a) * rr)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        shape(ctx, p, fill: fill, stroke: stroke, lineWidth: lineWidth)
    }

    static func palm(_ ctx: CGContext, base: CGPoint, height: CGFloat, lean: CGFloat, color: CGColor, W: CGFloat) {
        let top = CGPoint(x: base.x + lean, y: base.y + height)
        let w0 = W * 0.013, w1 = W * 0.006
        let trunk = CGMutablePath()
        trunk.move(to: CGPoint(x: base.x - w0, y: base.y))
        trunk.addQuadCurve(to: CGPoint(x: top.x - w1, y: top.y), control: CGPoint(x: base.x + lean * 0.05 - w0, y: base.y + height * 0.55))
        trunk.addLine(to: CGPoint(x: top.x + w1, y: top.y))
        trunk.addQuadCurve(to: CGPoint(x: base.x + w0, y: base.y), control: CGPoint(x: base.x + lean * 0.05 + w0, y: base.y + height * 0.55))
        trunk.closeSubpath()
        ctx.setFillColor(color)
        ctx.addPath(trunk); ctx.fillPath()
        let fronds = 9
        let len = height * 0.46
        for k in 0..<fronds {
            let th = CGFloat.pi * (0.04 + 0.92 * CGFloat(k) / CGFloat(fronds - 1))
            let tip = CGPoint(x: top.x + cos(th) * len, y: top.y + sin(th) * len * 0.42 - len * 0.34)
            let c1 = CGPoint(x: top.x + cos(th) * len * 0.55, y: top.y + sin(th) * len * 0.78 + len * 0.12)
            let c2 = CGPoint(x: top.x + cos(th) * len * 0.55, y: top.y + sin(th) * len * 0.78 - len * 0.08)
            let f = CGMutablePath()
            f.move(to: top)
            f.addQuadCurve(to: tip, control: c1)
            f.addQuadCurve(to: top, control: c2)
            f.closeSubpath()
            ctx.addPath(f); ctx.fillPath()
        }
    }

    /// A perspective grid on the ground below `horizon` (CoreGraphics y, up).
    static func gridFloor(_ ctx: CGContext, W: CGFloat, horizon: CGFloat, color: RGB8, glow: RGB8) {
        ctx.saveGState()
        ctx.setLineWidth(W * 0.0022)
        ctx.setShadow(offset: .zero, blur: W * 0.012, color: glow.cg)
        ctx.setStrokeColor(color.cg.copy(alpha: 0.9) ?? color.cg)
        let lines = 15
        for i in 1...lines {
            let t = pow(CGFloat(i) / CGFloat(lines), 2.1)
            let y = horizon - t * horizon
            ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: W, y: y))
        }
        let vp = CGPoint(x: 0.5 * W, y: horizon)
        for j in -14...14 {
            ctx.move(to: vp)
            ctx.addLine(to: CGPoint(x: 0.5 * W + CGFloat(j) * 0.22 * W, y: 0))
        }
        ctx.strokePath()
        ctx.setLineWidth(W * 0.004)
        ctx.setStrokeColor(glow.cg)
        ctx.move(to: CGPoint(x: 0, y: horizon)); ctx.addLine(to: CGPoint(x: W, y: horizon))
        ctx.strokePath()
        ctx.restoreGState()
    }

    // MARK: Comic pop art

    static func comicArt(_ cv: Canvas, _ prep: Prepared, _ subjectMode: Bool, _ rng: inout RNG) {
        let ctx = cv.ctx, W = CGFloat(cv.w), H = CGFloat(cv.h)
        let black = RGB8(16, 14, 24), red = RGB8(232, 40, 50), cream = RGB8(255, 246, 226), yellow = RGB8(255, 214, 40)
        ctx.setFillColor(yellow.cg)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        // Speed rays out of the middle.
        let centre = CGPoint(x: 0.5 * W, y: 0.46 * H)
        let rays = 40
        for k in 0..<rays where k % 2 == 0 {
            let a0 = CGFloat(k) / CGFloat(rays) * 2 * CGFloat.pi, a1 = CGFloat(k + 1) / CGFloat(rays) * 2 * CGFloat.pi
            let p = CGMutablePath()
            p.move(to: centre)
            p.addLine(to: CGPoint(x: centre.x + cos(a0) * 2 * H, y: centre.y + sin(a0) * 2 * H))
            p.addLine(to: CGPoint(x: centre.x + cos(a1) * 2 * H, y: centre.y + sin(a1) * 2 * H))
            p.closeSubpath()
            ctx.setFillColor(RGB8(255, 238, 120).cg)
            ctx.addPath(p); ctx.fillPath()
        }
        // Ben-Day dots, big at the bottom and in the top-right corner.
        let step = W / 30
        var row = 0
        var gy: CGFloat = 0
        while gy < H + step {
            var gx: CGFloat = row % 2 == 0 ? 0 : step / 2
            while gx < W + step {
                let tb = max(0, min(1, (0.5 - gy / H) / 0.5))
                let tc = max(0, min(1, 1 - hypot(gx - W, gy - H) / (0.55 * W)))
                let t = max(tb, tc)
                let radius = step * 0.5 * pow(t, 0.9)
                if radius > 1 {
                    ctx.setFillColor(red.cg)
                    ctx.fillEllipse(in: CGRect(x: gx - radius, y: gy - radius, width: radius * 2, height: radius * 2))
                }
                gx += step
            }
            gy += step / 2
            row += 1
        }
        paint(cv, prepared: prep, spec: spec(for: .comic), sticker: false, inset: 0, bottomBand: 0, seed: rng.next(), subjectMode: subjectMode)

        // Title burst, speech bubble, caption strip, panel border.
        let burst = burstPath(c: CGPoint(x: 0.40 * W, y: 0.865 * H), rx: 0.40 * W, ry: 0.125 * H, spikes: 16, inner: 0.74, rng: &rng)
        shape(ctx, burst, fill: cream.cg, stroke: black.cg, lineWidth: W * 0.006, shadow: red.cg, shadowOffset: CGSize(width: W * 0.014, height: -W * 0.014))

        let body = box(W, H, 0.07, 0.78, 0.86, 0.115)
        let bubble = CGMutablePath()
        bubble.addRoundedRect(in: body, cornerWidth: body.height * 0.5, cornerHeight: body.height * 0.5)
        let tail = CGMutablePath()
        tail.move(to: CGPoint(x: 0.30 * W, y: body.maxY - 4))
        tail.addLine(to: CGPoint(x: 0.35 * W, y: body.maxY + 0.05 * H))
        tail.addLine(to: CGPoint(x: 0.43 * W, y: body.maxY - 4))
        tail.closeSubpath()
        let both = CGMutablePath()
        both.addPath(bubble); both.addPath(tail)
        shape(ctx, both, fill: RGB8(255, 255, 255).cg, stroke: black.cg, lineWidth: W * 0.005, shadow: black.cg, shadowOffset: CGSize(width: W * 0.008, height: -W * 0.008))

        let strip = box(W, H, 0.04, 0.925, 0.92, 0.04)
        let stripPath = CGPath(rect: strip, transform: nil)
        shape(ctx, stripPath, fill: yellow.cg, stroke: black.cg, lineWidth: W * 0.004)

        ctx.setStrokeColor(black.cg)
        ctx.setLineWidth(W * 0.024)
        ctx.stroke(CGRect(x: 0, y: 0, width: W, height: H).insetBy(dx: W * 0.012, dy: W * 0.012))
        speckle(cv, seed: rng.next(), density: 0.008, amount: 22)
    }

    // MARK: City pop

    static func cityPopArt(_ cv: Canvas, _ prep: Prepared, _ subjectMode: Bool, _ rng: inout RNG) {
        let ctx = cv.ctx, W = CGFloat(cv.w), H = CGFloat(cv.h)
        let horizon = H * 0.36
        let skyRect = CGRect(x: 0, y: horizon, width: W, height: H - horizon)
        let skyStops: [(CGFloat, RGB8)] = [(0, RGB8(26, 10, 78)), (0.45, RGB8(120, 58, 170)), (0.78, RGB8(255, 96, 160)), (1, RGB8(255, 190, 120))]
        linearGradient(ctx, rect: skyRect, stops: skyStops)
        for _ in 0..<70 {
            let x = rf(&rng, 0, 1) * W, y = horizon + (0.35 + 0.65 * rf(&rng, 0, 1)) * (H - horizon)
            let r = (1 + 2.4 * rf(&rng, 0, 1)) * W / 1280
            ctx.setFillColor(RGB8(255, 240, 255).cg.copy(alpha: 0.4 + 0.5 * rf(&rng, 0, 1)) ?? RGB8(255, 255, 255).cg)
            ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
        // The striped sun.
        let sunC = CGPoint(x: 0.5 * W, y: horizon + 0.27 * H), sunR = 0.27 * W
        blob(ctx, sunC, sunR * 1.9, RGB8(255, 100, 170), 0.5)
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: sunC.x - sunR, y: sunC.y - sunR, width: sunR * 2, height: sunR * 2))
        ctx.clip()
        linearGradient(ctx, rect: CGRect(x: sunC.x - sunR, y: sunC.y - sunR, width: sunR * 2, height: sunR * 2),
                       stops: [(0, RGB8(255, 240, 140)), (0.5, RGB8(255, 150, 120)), (1, RGB8(255, 60, 150))])
        ctx.restoreGState()
        for i in 0..<7 {
            let yc = sunC.y - sunR * (0.12 + 0.13 * CGFloat(i))
            let th = sunR * (0.02 + 0.017 * CGFloat(i))
            // Cut a slit: paint the sky again, laid out over the whole sky, inside the slit only.
            linearGradient(ctx, rect: skyRect, clip: CGRect(x: sunC.x - sunR - 4, y: yc - th / 2, width: sunR * 2 + 8, height: th), stops: skyStops)
        }
        blob(ctx, CGPoint(x: 0.5 * W, y: horizon), 0.75 * W, RGB8(255, 110, 190), 0.45)
        // Skyline.
        var x: CGFloat = -0.01 * W
        while x < W {
            let bw = W * rf(&rng, 0.025, 0.065), bh = H * (0.012 + 0.07 * CGFloat(pow(rng.float(), 2)))
            ctx.setFillColor(RGB8(46, 16, 88).cg)
            ctx.fill(CGRect(x: x, y: horizon - 1, width: bw, height: bh + 1))
            ctx.setFillColor(RGB8(255, 214, 120).cg.copy(alpha: 0.8) ?? RGB8(255, 214, 120).cg)
            var wy = horizon + bh * 0.2
            while wy < horizon + bh - 4 {
                if rng.float() < 0.5 { ctx.fill(CGRect(x: x + bw * 0.2, y: wy, width: bw * 0.18, height: W * 0.004)) }
                if rng.float() < 0.5 { ctx.fill(CGRect(x: x + bw * 0.6, y: wy, width: bw * 0.18, height: W * 0.004)) }
                wy += W * 0.012
            }
            x += bw + W * 0.004
        }
        // The ground and its neon grid.
        linearGradient(ctx, rect: CGRect(x: 0, y: 0, width: W, height: horizon), stops: [(0, RGB8(70, 16, 112)), (1, RGB8(14, 4, 36))])
        gridFloor(ctx, W: W, horizon: horizon, color: RGB8(255, 70, 180), glow: RGB8(255, 130, 220))
        // Palms on both sides.
        palm(ctx, base: CGPoint(x: 0.05 * W, y: 0.06 * H), height: 0.44 * H, lean: 0.07 * W, color: RGB8(22, 6, 46).cg, W: W)
        palm(ctx, base: CGPoint(x: 0.96 * W, y: 0.05 * H), height: 0.5 * H, lean: -0.08 * W, color: RGB8(22, 6, 46).cg, W: W)

        paint(cv, prepared: prep, spec: spec(for: .cityPop), sticker: false, inset: 0, bottomBand: 0, seed: rng.next(), subjectMode: subjectMode)
        speckle(cv, seed: rng.next(), density: 0.012, amount: 14)
    }

    // MARK: Cyberpunk neon and vaporwave glitch

    static func cyberArt(_ cv: Canvas, _ prep: Prepared, _ subjectMode: Bool, _ rng: inout RNG) {
        let ctx = cv.ctx, W = CGFloat(cv.w), H = CGFloat(cv.h)
        let horizon = H * 0.34
        let skyRect = CGRect(x: 0, y: horizon, width: W, height: H - horizon)
        let skyStops: [(CGFloat, RGB8)] = [(0, RGB8(4, 2, 16)), (0.55, RGB8(26, 6, 70)), (1, RGB8(150, 14, 130))]
        linearGradient(ctx, rect: skyRect, stops: skyStops)
        // Moon with slits.
        let moonC = CGPoint(x: 0.5 * W, y: horizon + 0.3 * H), moonR = 0.22 * W
        blob(ctx, moonC, moonR * 2.1, RGB8(255, 30, 170), 0.5)
        let moonRect = CGRect(x: moonC.x - moonR, y: moonC.y - moonR, width: moonR * 2, height: moonR * 2)
        ctx.saveGState()
        ctx.addEllipse(in: moonRect); ctx.clip()
        linearGradient(ctx, rect: moonRect, stops: [(0, RGB8(0, 235, 255)), (0.5, RGB8(190, 90, 255)), (1, RGB8(255, 30, 170))])
        ctx.restoreGState()
        for i in 0..<6 {
            let yc = moonC.y - moonR * (0.1 + 0.14 * CGFloat(i))
            let th = moonR * (0.018 + 0.018 * CGFloat(i))
            linearGradient(ctx, rect: skyRect, clip: CGRect(x: moonC.x - moonR - 2, y: yc - th / 2, width: moonR * 2 + 4, height: th), stops: skyStops)
        }
        // Two rows of towers with lit windows.
        for layer in 0..<2 {
            var x: CGFloat = -0.01 * W
            while x < W {
                let bw = W * rf(&rng, 0.03, 0.07)
                let tall: CGFloat = layer == 0 ? 0.2 : 0.12
                let bh: CGFloat = H * ((layer == 0 ? 0.05 : 0.03) + tall * CGFloat(rng.float()))
                let body = CGRect(x: x, y: horizon - 1, width: bw, height: bh + 1)
                ctx.setFillColor(layer == 0 ? RGB8(22, 10, 56).cg : RGB8(8, 5, 26).cg)
                ctx.fill(body)
                ctx.setStrokeColor(RGB8(0, 235, 255).cg.copy(alpha: layer == 0 ? 0.55 : 0.9) ?? RGB8(0, 235, 255).cg)
                ctx.setLineWidth(W * 0.0018)
                ctx.move(to: CGPoint(x: body.minX, y: body.minY)); ctx.addLine(to: CGPoint(x: body.minX, y: body.maxY)); ctx.addLine(to: CGPoint(x: body.maxX, y: body.maxY))
                ctx.strokePath()
                let cell = W * 0.012
                var wy = body.minY + cell
                while wy < body.maxY - cell {
                    var wx = body.minX + cell
                    while wx < body.maxX - cell * 1.2 {
                        if rng.float() < 0.28 {
                            let c = rng.float() < 0.5 ? RGB8(0, 235, 255) : (rng.float() < 0.6 ? RGB8(255, 40, 190) : RGB8(255, 230, 90))
                            ctx.setFillColor(c.cg.copy(alpha: 0.85) ?? c.cg)
                            ctx.fill(CGRect(x: wx, y: wy, width: cell * 0.55, height: cell * 0.4))
                        }
                        wx += cell
                    }
                    wy += cell
                }
                x += bw + W * 0.003
            }
        }
        linearGradient(ctx, rect: CGRect(x: 0, y: 0, width: W, height: horizon), stops: [(0, RGB8(26, 6, 70)), (1, RGB8(4, 2, 14))])
        gridFloor(ctx, W: W, horizon: horizon, color: RGB8(0, 235, 255), glow: RGB8(0, 235, 255))

        paint(cv, prepared: prep, spec: spec(for: .cyber), sticker: false, inset: 0, bottomBand: 0, seed: rng.next(), subjectMode: subjectMode)
        glitch(cv, &rng)
    }

    /// Colour channels pulled apart, a few torn bands and scanlines.
    static func glitch(_ cv: Canvas, _ rng: inout RNG) {
        let W = cv.w, H = cv.h, p = cv.p
        let orig = Array(UnsafeBufferPointer(start: p, count: W * H * 4))
        var shift = [Int](repeating: 0, count: H)
        var split = [Int](repeating: 0, count: H)
        let s0 = max(2, W / 260)
        for _ in 0..<10 {
            let y0 = min(H - 1, Int(rng.float() * Double(H)))
            let bh = max(2, Int((0.006 + 0.03 * rng.float()) * Double(H)))
            let sh = Int((rng.float() - 0.5) * 0.14 * Double(W))
            for y in y0..<min(H, y0 + bh) { shift[y] = sh; split[y] = s0 * 3 }
        }
        for y in 0..<H {
            let sh = shift[y], sp = s0 + split[y]
            let scan: Float = (y % 3 == 0) ? 0.8 : 1
            for x in 0..<W {
                let xr = min(W - 1, max(0, x + sh - sp)), xg = min(W - 1, max(0, x + sh)), xb = min(W - 1, max(0, x + sh + sp))
                let o = (y * W + x) * 4
                p[o] = UInt8(Float(orig[(y * W + xr) * 4]) * scan)
                p[o + 1] = UInt8(Float(orig[(y * W + xg) * 4 + 1]) * scan)
                p[o + 2] = UInt8(Float(orig[(y * W + xb) * 4 + 2]) * scan)
            }
        }
    }

    // MARK: Anime end screen

    static func animeStillArt(_ cv: Canvas, _ prep: Prepared, _ subjectMode: Bool, _ rng: inout RNG) {
        let ctx = cv.ctx, W = CGFloat(cv.w), H = CGFloat(cv.h)
        linearGradient(ctx, rect: CGRect(x: 0, y: 0, width: W, height: H),
                       stops: [(0, RGB8(58, 98, 190)), (0.5, RGB8(150, 190, 240)), (0.78, RGB8(255, 214, 196)), (1, RGB8(255, 226, 170))])
        // Cumulus clouds: a lilac underside and white bumps.
        for _ in 0..<7 {
            let cx = rf(&rng, 0.05, 0.95) * W, cy = (0.35 + 0.6 * rf(&rng, 0, 1)) * H
            let s = W * rf(&rng, 0.07, 0.16)
            ctx.setFillColor(RGB8(206, 198, 242).cg)
            ctx.fillEllipse(in: CGRect(x: cx - s * 1.5, y: cy - s * 0.45, width: s * 3, height: s * 0.8))
            ctx.setFillColor(RGB8(255, 255, 255).cg)
            for k in 0..<5 {
                let dx = (CGFloat(k) - 2) * s * 0.55
                let wob = CGFloat(abs(sin(Double(k) * 1.7 + Double(cx))))
                let r = s * (0.55 + 0.25 * wob)
                ctx.fillEllipse(in: CGRect(x: cx + dx - r * 0.6, y: cy - r * 0.15, width: r * 1.2, height: r * 1.1))
            }
        }
        // Far and near hills.
        func hills(_ base: CGFloat, _ amp: CGFloat, _ color: RGB8, _ phase: CGFloat) {
            let p = CGMutablePath()
            p.move(to: CGPoint(x: 0, y: 0))
            p.addLine(to: CGPoint(x: 0, y: base))
            var x: CGFloat = 0
            while x <= W {
                p.addLine(to: CGPoint(x: x, y: base + sin(x / W * 5 + phase) * amp + sin(x / W * 11 + phase * 2) * amp * 0.4))
                x += W / 40
            }
            p.addLine(to: CGPoint(x: W, y: 0))
            p.closeSubpath()
            ctx.setFillColor(color.cg); ctx.addPath(p); ctx.fillPath()
        }
        hills(0.20 * H, 0.03 * H, RGB8(120, 136, 196), 0.7)
        hills(0.12 * H, 0.025 * H, RGB8(52, 102, 120), 2.4)
        // A power pole with sagging wires.
        let pole = 0.07 * W
        ctx.setStrokeColor(RGB8(40, 44, 84).cg)
        ctx.setLineWidth(W * 0.008)
        ctx.move(to: CGPoint(x: pole, y: 0.05 * H)); ctx.addLine(to: CGPoint(x: pole, y: 0.64 * H)); ctx.strokePath()
        ctx.setLineWidth(W * 0.006)
        for yy in [0.62, 0.575] as [CGFloat] {
            ctx.move(to: CGPoint(x: pole - W * 0.05, y: yy * H)); ctx.addLine(to: CGPoint(x: pole + W * 0.05, y: yy * H)); ctx.strokePath()
        }
        ctx.setLineWidth(W * 0.0022)
        for k in 0..<3 {
            let y0 = (0.62 - 0.02 * CGFloat(k)) * H
            ctx.move(to: CGPoint(x: pole, y: y0))
            ctx.addQuadCurve(to: CGPoint(x: W * 1.05, y: y0 - 0.05 * H), control: CGPoint(x: W * 0.55, y: y0 - 0.1 * H))
            ctx.strokePath()
        }

        paint(cv, prepared: prep, spec: spec(for: .animeStill), sticker: false, inset: 0, bottomBand: 0, seed: rng.next(), subjectMode: subjectMode)

        // A warm light leak from the top-right corner.
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let leak = [CGColor(red: 1, green: 0.62, blue: 0.3, alpha: 0.6), CGColor(red: 1, green: 0.5, blue: 0.4, alpha: 0)] as CFArray
        if let g = CGGradient(colorsSpace: cs, colors: leak, locations: [0, 1]) {
            ctx.saveGState()
            ctx.setBlendMode(.screen)
            ctx.drawRadialGradient(g, startCenter: CGPoint(x: W, y: H), startRadius: 0, endCenter: CGPoint(x: W, y: H), endRadius: 0.95 * W, options: [])
            ctx.restoreGState()
        }
        // Bloom: the bright parts glow into their surroundings.
        let n = cv.w * cv.h, p = cv.p
        var bright = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let l = (0.299 * Float(p[i * 4]) + 0.587 * Float(p[i * 4 + 1]) + 0.114 * Float(p[i * 4 + 2])) / 255
            bright[i] = clamp01((l - 0.62) / 0.38)
        }
        let bloom = boxBlur(bright, w: cv.w, h: cv.h, radius: max(4, cv.w / 90), passes: 3)
        for i in 0..<n {
            let b = bloom[i] * 0.55
            if b <= 0.002 { continue }
            let o = i * 4
            store(p, o, Float(p[o]) + (255 - Float(p[o])) * b, Float(p[o + 1]) + (232 - Float(p[o + 1])) * b, Float(p[o + 2]) + (214 - Float(p[o + 2])) * b)
        }
        speckle(cv, seed: rng.next(), density: 0.16, amount: 9)
        // Film letterbox.
        ctx.setFillColor(RGB8(4, 4, 8).cg)
        ctx.fill(CGRect(x: 0, y: H * 0.925, width: W, height: H * 0.075))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H * 0.075))
    }

    // MARK: Text for the scene looks

    static func drawExtraText(_ text: PosterSetText, look: PosterLook, in ctx: CGContext, size: CGSize, seed: UInt64) {
        let W = size.width, H = size.height
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { box(W, H, x, y, w, h) }
        let side = text.sideLines.joined(separator: "  ·  ")
        let black = RGB8(16, 14, 24)
        switch look {
        case .comic:
            line(text.title.uppercased(), font: pick(["Impact"]), rect: r(0.1, 0.075, 0.6, 0.115), ctx: ctx, fill: RGB8(232, 40, 50).cg,
                 stroke: black.cg, strokeWidth: W * 0.006, angle: 0.04, slant: -0.1)
            line(text.tagline.uppercased(), font: pick(["ChalkboardSE-Bold", "ComicSansMS-Bold", "MarkerFelt-Wide"]), rect: r(0.12, 0.795, 0.76, 0.082), ctx: ctx, fill: black.cg)
            if !side.isEmpty {
                line(side.uppercased(), font: pick(["AmericanTypewriter-Bold", "Courier-Bold"]), rect: r(0.06, 0.93, 0.88, 0.028), ctx: ctx, fill: black.cg)
            }
            if !text.signature.isEmpty {
                line(text.signature, font: pick(["MarkerFelt-Wide"]), rect: r(0.66, 0.735, 0.28, 0.03), ctx: ctx, fill: black.cg, stroke: RGB8(255, 246, 226).cg, strokeWidth: W * 0.003)
            }
        case .cityPop:
            line(text.title.uppercased(), font: pick(["AvenirNext-HeavyItalic", "Futura-CondensedExtraBold", "Impact"]), rect: r(0.06, 0.065, 0.88, 0.12), ctx: ctx,
                 fill: RGB8(255, 244, 214).cg, stroke: RGB8(74, 24, 120).cg, strokeWidth: W * 0.006,
                 shadow: RGB8(255, 70, 170).cg, shadowOffset: CGSize(width: W * 0.012, height: -W * 0.012),
                 glow: RGB8(255, 110, 200).cg, glowBlur: W * 0.03)
            let jp = Array("シティポップ")
            let jpFont = pick(["HiraginoSans-W6", "HiraginoSans-W3", "HiraMaruProN-W4", "Helvetica-Bold"])
            for (i, ch) in jp.enumerated() {
                line(String(ch), font: jpFont, rect: r(0.88, 0.22 + CGFloat(i) * 0.062, 0.075, 0.056), ctx: ctx, fill: RGB8(255, 255, 255).cg,
                     glow: RGB8(255, 90, 190).cg, glowBlur: W * 0.016)
            }
            line(text.tagline.uppercased(), font: pick(["AvenirNext-DemiBold", "HelveticaNeue-Bold"]), rect: r(0.1, 0.84, 0.8, 0.045), ctx: ctx,
                 fill: RGB8(120, 244, 255).cg, tracking: W * 0.01, glow: RGB8(60, 220, 255).cg, glowBlur: W * 0.02)
            if !side.isEmpty {
                line(side.uppercased(), font: pick(["AvenirNext-Medium", "HelveticaNeue"]), rect: r(0.1, 0.896, 0.8, 0.022), ctx: ctx, fill: RGB8(255, 170, 224).cg, tracking: W * 0.006)
            }
            if !text.signature.isEmpty {
                line(text.signature, font: pick(["AvenirNext-Regular"]), rect: r(0.62, 0.95, 0.3, 0.028), ctx: ctx, fill: RGB8(255, 255, 255).cg)
            }
        case .cyber:
            line(text.title.uppercased(), font: pick(["Futura-CondensedExtraBold", "Impact"]), rect: r(0.05, 0.06, 0.9, 0.13), ctx: ctx,
                 fill: RGB8(228, 255, 255).cg, shadow: RGB8(255, 30, 190).cg, shadowOffset: CGSize(width: W * 0.011, height: -W * 0.004),
                 tracking: W * 0.004, glow: RGB8(0, 235, 255).cg, glowBlur: W * 0.03)
            line(text.tagline.uppercased(), font: pick(["Menlo-Bold", "Courier-Bold"]), rect: r(0.08, 0.872, 0.84, 0.038), ctx: ctx,
                 fill: RGB8(0, 235, 255).cg, tracking: W * 0.008, glow: RGB8(0, 235, 255).cg, glowBlur: W * 0.014)
            if !side.isEmpty {
                line(side.uppercased(), font: pick(["Menlo-Regular", "Courier"]), rect: CGRect(x: 0.05 * W - 0.3 * H, y: 0.5 * H - 0.014 * W, width: 0.6 * H, height: 0.028 * W), ctx: ctx,
                     fill: RGB8(255, 70, 200).cg, angle: CGFloat.pi / 2, tracking: W * 0.006)
            }
            if !text.signature.isEmpty {
                line(text.signature, font: pick(["Menlo-Regular", "Courier"]), rect: r(0.62, 0.95, 0.32, 0.026), ctx: ctx, fill: RGB8(190, 255, 255).cg)
            }
        case .animeStill:
            line(text.title, font: pick(["HiraginoSans-W3", "AvenirNext-Medium", "HelveticaNeue-Light"]), rect: r(0.08, 0.842, 0.84, 0.04), ctx: ctx,
                 fill: RGB8(255, 255, 255).cg, stroke: RGB8(20, 24, 50).cg, strokeWidth: W * 0.002,
                 shadow: RGB8(0, 0, 0).cg.copy(alpha: 0.55) ?? RGB8(0, 0, 0).cg, shadowOffset: CGSize(width: W * 0.002, height: -W * 0.003))
            line(text.tagline, font: pick(["HiraginoSans-W3", "AvenirNext-Regular"]), rect: r(0.2, 0.94, 0.6, 0.02), ctx: ctx, fill: RGB8(190, 196, 224).cg, tracking: W * 0.003)
            if !side.isEmpty {
                line(side, font: pick(["HiraginoSans-W3", "AvenirNext-Regular"]), rect: r(0.1, 0.027, 0.8, 0.02), ctx: ctx, fill: RGB8(190, 196, 224).cg, tracking: W * 0.003)
            }
            if !text.signature.isEmpty {
                line(text.signature, font: pick(["HiraginoSans-W3", "AvenirNext-Regular"]), rect: r(0.62, 0.89, 0.3, 0.022), ctx: ctx, fill: RGB8(255, 255, 255).cg)
            }
        case .multiExposure, .indie, .character:
            drawInkText(text, look: look, in: ctx, size: size)
        default:
            break
        }
    }
}
