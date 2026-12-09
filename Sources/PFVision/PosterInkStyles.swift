import Foundation
import CoreGraphics
import CoreImage
import CoreText
import Vision

// Print-style looks (risograph multi-exposure and indie gig poster) and the cartoon character look.

extension PosterSet {
    // MARK: Small pixel tools

    static func edgeMap(_ a: [Float], W: Int, H: Int) -> [Float] {
        var mag = [Float](repeating: 0, count: W * H)
        guard W > 2, H > 2 else { return mag }
        for y in 1..<(H - 1) {
            for x in 1..<(W - 1) {
                let j = y * W + x
                let gx = (a[j - W + 1] + 2 * a[j + 1] + a[j + W + 1]) - (a[j - W - 1] + 2 * a[j - 1] + a[j + W - 1])
                let gy = (a[j + W - 1] + 2 * a[j + W] + a[j + W + 1]) - (a[j - W - 1] + 2 * a[j - W] + a[j - W + 1])
                mag[j] = (gx * gx + gy * gy).squareRoot()
            }
        }
        return mag
    }

    /// The `q` percentile of `a`, looking only at pixels the mask covers.
    static func percentile(_ a: [Float], inside m: [Float], _ q: Double) -> Float {
        var s: [Float] = []
        var i = 0
        while i < a.count { if m[i] > 0.5 { s.append(a[i]) }; i += 11 }
        guard !s.isEmpty else { return percentile(a, q) }
        s.sort()
        return s[min(s.count - 1, max(0, Int(q * Double(s.count - 1))))]
    }

    /// Ink laid over the paper colour (multiply), a little translucent like real riso ink.
    @inline(__always) static func inkOver(_ c: inout (Float, Float, Float), _ cov: Float, _ ink: (Float, Float, Float)) {
        let a = cov * 0.92
        c.0 *= 1 - a * (1 - ink.0 / 255)
        c.1 *= 1 - a * (1 - ink.1 / 255)
        c.2 *= 1 - a * (1 - ink.2 / 255)
    }

    // MARK: Riso multi-exposure street poster

    static func multiExposureArt(_ cv: Canvas, _ prep: Prepared, _ rng: inout RNG) {
        let W = cv.w, H = cv.h, n = W * H, p = cv.p
        let scale = Float(W) / 1600
        let luma = lumaOf(prep.rgba, count: n)
        let sm = boxBlur(luma, w: W, h: H, radius: max(1, Int(2 * scale)), passes: 1)
        let lo = percentile(sm, 0.04), hi = percentile(sm, 0.96)
        let span = max(0.08, hi - lo)
        var dA = [Float](repeating: 0, count: n)
        for i in 0..<n { dA[i] = clamp01(1 - (sm[i] - lo) / span) }
        // Second exposure: the same picture, mirrored and enlarged about the upper middle.
        var dB = [Float](repeating: 0, count: n)
        let zoom: Float = 1.45
        let cx = Float(W) * 0.5, cy = Float(H) * 0.34
        for y in 0..<H {
            for x in 0..<W {
                let sx = cx - (Float(x) - cx) / zoom
                let sy = cy + (Float(y) - cy) / zoom
                dB[y * W + x] = bilinear(dA, W, H, sx, sy)
            }
        }
        let cell = max(4, 12 * scale)
        let gridPink = DotGrid(degrees: 15, cell: cell), gridTeal = DotGrid(degrees: 75, cell: cell)
        let paper: (Float, Float, Float) = (244, 236, 216)
        let pink: (Float, Float, Float) = (255, 72, 176), teal: (Float, Float, Float) = (0, 150, 178), yellow: (Float, Float, Float) = (255, 214, 0)
        let fw = Float(W), fh = Float(H)
        let sunX = fw * 0.72, sunY = fh * 0.26, sunR = fw * 0.17
        let seed = rng.next()
        for y in 0..<H {
            let fy = Float(y) / fh
            let fade = 1 - smooth01((fy - 0.74) / 0.05)        // bare paper under the title
            let tealStrength = 0.45 + 0.55 * clamp01(fy * 1.4)
            for x in 0..<W {
                let ia = min(n - 1, (min(H - 1, y + 2)) * W + min(W - 1, x + 3))
                let ib = max(0, y - 3) * W + max(0, x - 2)
                let hp = gridPink.at(x, y), ht = gridTeal.at(x, y)
                var covP = clamp01((dA[ia] * 1.08 - (1 - hp)) * 7 + 0.5)
                var covT = clamp01((dB[ib] * tealStrength * 1.12 - (1 - ht)) * 7 + 0.5)
                let dist = ((Float(x) - sunX) * (Float(x) - sunX) + (Float(y) - sunY) * (Float(y) - sunY)).squareRoot()
                var covY = clamp01((sunR - dist) / 1.5)
                let g1 = hash2(x, y, seed), g2 = hash2(y, x, seed &+ 5), g3 = hash2(x / 2, y / 2, seed &+ 9)
                covP *= 0.86 + 0.14 * g1
                covT *= 0.86 + 0.14 * g2
                covY *= 0.9 + 0.1 * g3
                covP *= fade; covT *= fade; covY *= fade
                var c = paper
                inkOver(&c, covY, yellow)
                inkOver(&c, covP, pink)
                inkOver(&c, covT, teal)
                // Paper fibres and folds.
                let fibre = (hash2(x / 2, y / 2, seed &+ 3) - 0.5) * 8
                var fold: Float = 1
                if abs(Float(x) - fw * 0.5) < 1.2 { fold *= 0.94 }
                if abs(fy - 0.333) < 0.0012 || abs(fy - 0.667) < 0.0012 { fold *= 0.95 }
                store(p, (y * W + x) * 4, c.0 * fold + fibre, c.1 * fold + fibre, c.2 * fold + fibre)
            }
        }
    }

    // MARK: Riso indie gig poster

    static func indieArt(_ cv: Canvas, _ prep: Prepared, _ rng: inout RNG) {
        let W = cv.w, H = cv.h, n = W * H, p = cv.p
        let scale = Float(W) / 1600
        let fw = Float(W), fh = Float(H)
        let luma = lumaOf(prep.rgba, count: n)
        let sm = boxBlur(luma, w: W, h: H, radius: max(1, Int(2 * scale)), passes: 1)
        let m01: [Float] = maskFloats(prep.mask, count: n)
        let hasMask = prep.mask != nil
        let halo: [Float] = hasMask ? dilate(m01, W: W, H: H, px: max(2, Int(14 * scale))) : m01
        let lo = percentile(sm, inside: m01, 0.04), hi = percentile(sm, inside: m01, 0.96)
        let span = max(0.08, hi - lo)
        // Edges of the photo become fine blue lines.
        let mag = edgeMap(sm, W: W, H: H)
        let thr = max(0.05, percentile(mag, inside: m01, 0.9))
        var lineBin = [Float](repeating: 0, count: n)
        for i in 0..<n where mag[i] > thr { lineBin[i] = 1 }
        let lines = boxBlur(lineBin, w: W, h: H, radius: max(1, Int(1.2 * scale)), passes: 1).map { min(1, $0 * 2) }

        // Ink coverage maps, each as the printer would lay it down.
        var covPink = [Float](repeating: 0, count: n), covBlue = [Float](repeating: 0, count: n)
        let circle = (x: fw * 0.7, y: fh * 0.3, r: fw * 0.3)
        let stripe = fw * 0.022
        let seed = rng.next()
        for y in 0..<H {
            let fy = Float(y) / fh
            for x in 0..<W {
                let i = y * W + x
                let fx = Float(x) / fw
                if fy > 0.865 && fy < 0.93 {
                    covPink[i] = 1                       // the bar the tagline sits on prints over everything
                } else if m01[i] > 0.5 {
                    let d = clamp01(1 - (sm[i] - lo) / span)
                    covPink[i] = clamp01((d - 0.28) * 14)
                    covBlue[i] = max(clamp01((d - 0.6) * 14), lines[i] * 0.9)
                } else if halo[i] < 0.5 {
                    let dist = (((Float(x) - circle.x) * (Float(x) - circle.x)) + ((Float(y) - circle.y) * (Float(y) - circle.y))).squareRoot()
                    let pk: Float = dist < circle.r ? 1 : 0
                    var bl: Float = 0
                    if fx < 0.5 && fy > 0.45 && fy < 0.85 {
                        let t = Float(y) / stripe
                        if t - floor(t) < 0.5 { bl = 1 }
                    }
                    if abs(dist - fw * 0.345) < fw * 0.004 { bl = 1 }
                    covPink[i] = pk; covBlue[i] = bl
                }
            }
        }
        let paper: (Float, Float, Float) = (246, 238, 220)
        let pink: (Float, Float, Float) = (255, 86, 160), blue: (Float, Float, Float) = (24, 110, 200)
        let offX = max(2, Int(4 * scale)), offY = max(2, Int(3 * scale))
        for y in 0..<H {
            for x in 0..<W {
                let i = y * W + x
                // Blue is printed a little off.
                let bx = min(W - 1, max(0, x - offX)), by = min(H - 1, max(0, y + offY))
                var cb = covBlue[by * W + bx]
                var cp = covPink[i]
                let g1 = hash2(x, y, seed), g2 = hash2(y, x, seed &+ 7)
                cp *= 0.86 + 0.14 * g1
                cb *= 0.86 + 0.14 * g2
                var c = paper
                inkOver(&c, cp, pink)
                inkOver(&c, cb, blue)
                let fibre = (hash2(x / 2, y / 2, seed &+ 3) - 0.5) * 8
                store(p, i * 4, c.0 + fibre, c.1 + fibre, c.2 + fibre)
            }
        }
    }

    // MARK: Cartoon character

    struct CartoonEye {
        var c: CGPoint           // centre, canvas pixels, top-left origin
        var w: CGFloat           // width of the eye
        var outline: [CGPoint]   // the eye's outline, canvas pixels
    }

    /// Where the eyes are, in canvas pixels (empty when no face is found).
    static func cartoonEyes(_ photo: CGImage, crop: CGRect, target: CGRect, W: Int, H: Int) -> [CartoonEye] {
        guard crop.width > 1, crop.height > 1 else { return [] }
        let t = target == .zero ? CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H)) : target
        var img = photo
        var k: CGFloat = 1
        let longest = CGFloat(max(photo.width, photo.height))
        if longest > 1400 {
            let kk = 1400 / longest
            let w = max(1, Int(CGFloat(photo.width) * kk)), h = max(1, Int(CGFloat(photo.height) * kk))
            if let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                c.interpolationQuality = .high
                c.draw(photo, in: CGRect(x: 0, y: 0, width: w, height: h))
                if let small = c.makeImage() { img = small; k = kk }
            }
        }
        let iw = CGFloat(img.width), ih = CGFloat(img.height)
        let req = VNDetectFaceLandmarksRequest()
        do { try VNImageRequestHandler(cgImage: img, options: [:]).perform([req]) } catch { return [] }
        var out: [CartoonEye] = []
        for face in (req.results ?? []).prefix(6) {
            guard face.boundingBox.width * iw >= 36, let lm = face.landmarks else { continue }
            for region in [lm.leftEye, lm.rightEye] {
                guard let region, region.pointCount >= 4 else { continue }
                let pts = region.pointsInImage(imageSize: CGSize(width: iw, height: ih))
                var mapped: [CGPoint] = []
                for q in pts {
                    let px = q.x / k, py = (ih - q.y) / k
                    mapped.append(CGPoint(x: t.minX + (px - crop.minX) / crop.width * t.width, y: t.minY + (py - crop.minY) / crop.height * t.height))
                }
                let xs = mapped.map { $0.x }, ys = mapped.map { $0.y }
                guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { continue }
                let c = CGPoint(x: (x0 + x1) / 2, y: (y0 + y1) / 2)
                let w = x1 - x0
                guard w > CGFloat(W) * 0.012, c.x > 0, c.x < CGFloat(W), c.y > 0, c.y < CGFloat(H) else { continue }
                out.append(CartoonEye(c: c, w: w, outline: mapped))
            }
        }
        return out
    }

    static let eyeBulge: Float = 0.5

    /// Magnifies the pixels around `centre` (a lens bulge), reading from `src` and writing into `dst`.
    static func bulge(into dst: inout [UInt8], from src: [UInt8], W: Int, H: Int, centre c: CGPoint, radius R: CGFloat) {
        let x0 = max(0, Int(c.x - R)), x1 = min(W - 1, Int(c.x + R)), y0 = max(0, Int(c.y - R)), y1 = min(H - 1, Int(c.y + R))
        guard x1 > x0, y1 > y0 else { return }
        let cx = Float(c.x), cy = Float(c.y), r = Float(R)
        for y in y0...y1 {
            for x in x0...x1 {
                let dx = Float(x) - cx, dy = Float(y) - cy
                let d2 = (dx * dx + dy * dy) / (r * r)
                guard d2 < 1 else { continue }
                let s = 1 - eyeBulge * (1 - d2) * (1 - d2)
                let sx = min(Float(W - 1), max(0, cx + dx * s)), sy = min(Float(H - 1), max(0, cy + dy * s))
                let ix = Int(sx), iy = Int(sy)
                let jx = min(W - 1, ix + 1), jy = min(H - 1, iy + 1)
                let tx = sx - Float(ix), ty = sy - Float(iy)
                for ch in 0..<3 {
                    let a = Float(src[(iy * W + ix) * 4 + ch]), b = Float(src[(iy * W + jx) * 4 + ch])
                    let cc = Float(src[(jy * W + ix) * 4 + ch]), d = Float(src[(jy * W + jx) * 4 + ch])
                    let v = (a * (1 - tx) + b * tx) * (1 - ty) + (cc * (1 - tx) + d * tx) * ty
                    dst[(y * W + x) * 4 + ch] = UInt8(max(0, min(255, v)))
                }
            }
        }
    }

    /// Where a point of the original picture ends up after the bulge.
    static func bulged(_ p: CGPoint, centre c: CGPoint, radius R: CGFloat) -> CGPoint {
        var q = p
        for _ in 0..<5 {
            let dx = Float(q.x - c.x), dy = Float(q.y - c.y)
            let d2 = min(1, (dx * dx + dy * dy) / Float(R * R))
            let s = max(0.35, 1 - eyeBulge * (1 - d2) * (1 - d2))
            q = CGPoint(x: c.x + (p.x - c.x) / CGFloat(s), y: c.y + (p.y - c.y) / CGFloat(s))
        }
        return q
    }

    /// Edge-preserving smoothing (a bilateral filter on a half-size copy): skin goes smooth, edges stay.
    static func cartoonSmooth(_ rgba: [UInt8], W: Int, H: Int) -> [UInt8] {
        let w = max(2, W / 2), h = max(2, H / 2)
        var small = [UInt8](repeating: 255, count: w * h * 4)
        rgba.withUnsafeBufferPointer { s in
            for y in 0..<h {
                for x in 0..<w {
                    let x0 = min(W - 1, x * 2), x1 = min(W - 1, x * 2 + 1), y0 = min(H - 1, y * 2), y1 = min(H - 1, y * 2 + 1)
                    for c in 0..<3 {
                        let v = Int(s[(y0 * W + x0) * 4 + c]) + Int(s[(y0 * W + x1) * 4 + c]) + Int(s[(y1 * W + x0) * 4 + c]) + Int(s[(y1 * W + x1) * 4 + c])
                        small[(y * w + x) * 4 + c] = UInt8(v / 4)
                    }
                }
            }
        }
        let radius = 3, span = 2 * radius + 1
        let sigmaS: Float = 2.4, sigmaR: Float = 42
        var spatial = [Float](repeating: 0, count: span * span)
        for dy in -radius...radius {
            for dx in -radius...radius { spatial[(dy + radius) * span + dx + radius] = exp(-Float(dx * dx + dy * dy) / (2 * sigmaS * sigmaS)) }
        }
        var lut = [Float](repeating: 0, count: 1024)
        for i in 0..<1024 { lut[i] = exp(-(Float(i) * 200) / (2 * sigmaR * sigmaR * 3)) }
        for _ in 0..<3 {
            var out = small
            small.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    for y in 0..<h {
                        for x in 0..<w {
                            let o = (y * w + x) * 4
                            let cr = Int(src[o]), cg = Int(src[o + 1]), cb = Int(src[o + 2])
                            var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
                            for dy in -radius...radius {
                                let yy = min(h - 1, max(0, y + dy))
                                for dx in -radius...radius {
                                    let xx = min(w - 1, max(0, x + dx))
                                    let q = (yy * w + xx) * 4
                                    let dr = Int(src[q]) - cr, dg = Int(src[q + 1]) - cg, db = Int(src[q + 2]) - cb
                                    let d2 = dr * dr + dg * dg + db * db
                                    let wt = spatial[(dy + radius) * span + dx + radius] * lut[min(1023, d2 / 200)]
                                    sr += wt * Float(src[q]); sg += wt * Float(src[q + 1]); sb += wt * Float(src[q + 2]); sw += wt
                                }
                            }
                            let inv = 1 / max(sw, 0.0001)
                            dst[o] = UInt8(min(255, sr * inv)); dst[o + 1] = UInt8(min(255, sg * inv)); dst[o + 2] = UInt8(min(255, sb * inv)); dst[o + 3] = 255
                        }
                    }
                }
            }
            small = out
        }
        guard let big = Canvas(w: W, h: H) else { return rgba }
        small.withUnsafeMutableBytes { raw in
            guard let sctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let img = sctx.makeImage() else { return }
            big.ctx.interpolationQuality = .high
            big.ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        }
        return Array(UnsafeBufferPointer(start: big.p, count: W * H * 4))
    }

    static func characterArt(_ cv: Canvas, _ prep: Prepared, photo: CGImage, subjectMode: Bool, rng: inout RNG) {
        let W = cv.w, H = cv.h, n = W * H, p = cv.p
        let fw = CGFloat(W), fh = CGFloat(H)
        let scale = Float(W) / 1600
        let ink = RGB8(44, 26, 52)
        let ctx = cv.ctx

        // Pastel backdrop with rays, dots and twinkles.
        linearGradient(ctx, rect: CGRect(x: 0, y: 0, width: fw, height: fh), stops: [(0, RGB8(255, 205, 232)), (1, RGB8(184, 214, 255))])
        let centre = CGPoint(x: 0.5 * fw, y: 0.5 * fh)
        for k in 0..<24 where k % 2 == 0 {
            let a0 = CGFloat(k) / 24 * 2 * CGFloat.pi, a1 = CGFloat(k + 1) / 24 * 2 * CGFloat.pi
            let path = CGMutablePath()
            path.move(to: centre)
            path.addLine(to: CGPoint(x: centre.x + cos(a0) * 2 * fh, y: centre.y + sin(a0) * 2 * fh))
            path.addLine(to: CGPoint(x: centre.x + cos(a1) * 2 * fh, y: centre.y + sin(a1) * 2 * fh))
            path.closeSubpath()
            ctx.setFillColor(RGB8(255, 255, 255).cg.copy(alpha: 0.22) ?? RGB8(255, 255, 255).cg)
            ctx.addPath(path); ctx.fillPath()
        }
        for _ in 0..<26 {
            let x = rf(&rng, 0, 1) * fw, y = rf(&rng, 0, 1) * fh
            let r = fw * rf(&rng, 0.012, 0.05)
            ctx.setFillColor(RGB8(255, 255, 255).cg.copy(alpha: 0.35) ?? RGB8(255, 255, 255).cg)
            ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
        for _ in 0..<12 {
            let x = rf(&rng, 0.05, 0.95) * fw, y = rf(&rng, 0.05, 0.95) * fh
            sparkle(ctx, c: CGPoint(x: x, y: y), r: fw * rf(&rng, 0.02, 0.05), fill: RGB8(255, 255, 255).cg, stroke: RGB8(255, 120, 190).cg, lineWidth: fw * 0.0035)
        }

        // Big eyes first (the pixels around each eye are pushed outwards), then smoothing.
        let eyes = cartoonEyes(photo, crop: prep.crop, target: prep.target, W: W, H: H)
        var src = prep.rgba
        if !eyes.isEmpty {
            let original = prep.rgba
            for e in eyes { bulge(into: &src, from: original, W: W, H: H, centre: e.c, radius: e.w * 1.3) }
        }
        let soft = cartoonSmooth(src, W: W, H: H)

        // Cel shading: a handful of flat tones, a little more colour, and nothing quite black.
        var cel = [UInt8](repeating: 255, count: n * 4)
        let levels: Float = 4
        for i in 0..<n {
            let o = i * 4
            let r = Float(soft[o]) / 255, g = Float(soft[o + 1]) / 255, b = Float(soft[o + 2]) / 255
            let y = min(1, (0.299 * r + 0.587 * g + 0.114 * b) * 1.16)
            let t = y * levels
            let fl = floor(t)
            let q = (fl + smooth01((t - fl - 0.42) / 0.16)) / levels
            let qq = 0.24 + 0.76 * q
            let ratio = min(2.2, max(0.55, (qq + 0.01) / (y + 0.01)))
            var cr = r * ratio, cg = g * ratio, cb = b * ratio
            let gray = 0.299 * cr + 0.587 * cg + 0.114 * cb
            cr = gray + (cr - gray) * 1.2; cg = gray + (cg - gray) * 1.2; cb = gray + (cb - gray) * 1.2
            cel[o] = UInt8(clamp01(cr) * 255); cel[o + 1] = UInt8(clamp01(cg) * 255); cel[o + 2] = UInt8(clamp01(cb) * 255)
        }

        // Ink: strong where the picture has an edge, light where one flat tone meets the next.
        let m01: [Float] = maskFloats(subjectMode ? prep.mask : nil, count: n)
        let sl = boxBlur(lumaOf(soft, count: n), w: W, h: H, radius: 1, passes: 1)
        let mag = edgeMap(sl, W: W, H: H)
        let thr = max(0.05, percentile(mag, inside: m01, 0.93))
        let celMag = edgeMap(boxBlur(lumaOf(cel, count: n), w: W, h: H, radius: 1, passes: 1), W: W, H: H)
        var lineBin = [Float](repeating: 0, count: n)
        for i in 0..<n {
            if mag[i] > thr { lineBin[i] = 1 } else if celMag[i] > 0.14 { lineBin[i] = 0.3 }
        }
        let thick = max(1, Int(1.5 * scale))
        let line = boxBlur(lineBin, w: W, h: H, radius: thick, passes: 1).map { min(1, $0 * 2.2) }

        // Put the character on the backdrop with a sticker outline.
        let c0: [Float] = subjectMode ? softCover(m01, W: W, H: H) : m01
        let ringInk: [Float] = subjectMode ? softCover(dilate(m01, W: W, H: H, px: max(2, Int(5 * scale))), W: W, H: H) : []
        let ringWhite: [Float] = subjectMode ? softCover(dilate(m01, W: W, H: H, px: max(4, Int(17 * scale))), W: W, H: H) : []
        for j in 0..<n {
            let o = j * 4
            var r = Float(p[o]), g = Float(p[o + 1]), b = Float(p[o + 2])
            if !ringWhite.isEmpty, ringWhite[j] > 0 {
                let a = ringWhite[j]; r += (255 - r) * a; g += (255 - g) * a; b += (255 - b) * a
            }
            if !ringInk.isEmpty, ringInk[j] > 0 {
                let a = ringInk[j]; r += (Float(ink.r) - r) * a; g += (Float(ink.g) - g) * a; b += (Float(ink.b) - b) * a
            }
            if c0[j] > 0 {
                var cr = Float(cel[o]), cg = Float(cel[o + 1]), cb = Float(cel[o + 2])
                let l = line[j]
                if l > 0 { cr += (Float(ink.r) - cr) * l; cg += (Float(ink.g) - cg) * l; cb += (Float(ink.b) - cb) * l }
                let a = c0[j]
                r += (cr - r) * a; g += (cg - g) * a; b += (cb - b) * a
            }
            store(p, o, r, g, b)
        }

        // Rosy cheeks, inked eyes and sparkles.
        for e in eyes {
            let cheek = CGPoint(x: e.c.x, y: fh - (e.c.y + e.w * 1.15))
            blob(ctx, cheek, e.w * 1.2, RGB8(255, 110, 150), 0.18)
        }
        for e in eyes {
            let R = e.w * 1.3
            let pts = e.outline.map { bulged($0, centre: e.c, radius: R) }
            let path = CGMutablePath()
            for (i, q) in pts.enumerated() {
                let pt = CGPoint(x: q.x, y: fh - q.y)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            path.closeSubpath()
            ctx.saveGState()
            ctx.setStrokeColor(ink.cg)
            ctx.setLineWidth(max(2, e.w * 0.075))
            ctx.setLineJoin(.round)
            ctx.addPath(path); ctx.strokePath()
            ctx.restoreGState()
            let big = e.w * 1.45
            let hi1 = CGPoint(x: e.c.x - big * 0.14, y: fh - (e.c.y - big * 0.1))
            let hi2 = CGPoint(x: e.c.x + big * 0.1, y: fh - (e.c.y + big * 0.09))
            ctx.setFillColor(RGB8(255, 255, 255).cg)
            ctx.fillEllipse(in: CGRect(x: hi1.x - big * 0.11, y: hi1.y - big * 0.11, width: big * 0.22, height: big * 0.22))
            ctx.fillEllipse(in: CGRect(x: hi2.x - big * 0.05, y: hi2.y - big * 0.05, width: big * 0.1, height: big * 0.1))
        }
        // A few twinkles near the character.
        for (x, y, s) in [(0.14, 0.2, 0.05), (0.86, 0.32, 0.04), (0.9, 0.62, 0.05)] as [(CGFloat, CGFloat, CGFloat)] {
            sparkle(ctx, c: CGPoint(x: x * fw, y: (1 - y) * fh), r: s * fw, fill: RGB8(255, 244, 150).cg, stroke: ink.cg, lineWidth: fw * 0.004)
        }
        // The pill the tagline sits in.
        let pill = box(fw, fh, 0.1, 0.862, 0.8, 0.075)
        let pillPath = CGPath(roundedRect: pill, cornerWidth: pill.height / 2, cornerHeight: pill.height / 2, transform: nil)
        shape(ctx, pillPath, fill: RGB8(255, 255, 255).cg, stroke: ink.cg, lineWidth: fw * 0.005,
              shadow: RGB8(255, 110, 180).cg, shadowOffset: CGSize(width: fw * 0.01, height: -fw * 0.01))
    }

    // MARK: Text for the print looks and the character

    static func drawInkText(_ text: PosterSetText, look: PosterLook, in ctx: CGContext, size: CGSize) {
        let W = size.width, H = size.height
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { box(W, H, x, y, w, h) }
        let side = text.sideLines.joined(separator: "  ·  ")
        let heavy = pick(["Futura-CondensedExtraBold", "Impact"])
        func vertical(_ s: String, centreX: CGFloat, centreY: CGFloat, length: CGFloat, thickness: CGFloat, font: String, fill: CGColor, angle: CGFloat) {
            line(s, font: font, rect: CGRect(x: centreX - length / 2, y: centreY - thickness / 2, width: length, height: thickness), ctx: ctx,
                 fill: fill, angle: angle, tracking: W * 0.005)
        }
        switch look {
        case .multiExposure:
            ctx.setBlendMode(.multiply)
            line(text.title.uppercased(), font: heavy, rect: r(0.05, 0.775, 0.9, 0.14), ctx: ctx, fill: RGB8(26, 24, 60).cg, tracking: W * 0.004)
            line(text.tagline.uppercased(), font: pick(["AvenirNext-Bold", "HelveticaNeue-Bold"]), rect: r(0.07, 0.925, 0.6, 0.03), ctx: ctx,
                 fill: RGB8(240, 40, 140).cg, tracking: W * 0.008)
            if !side.isEmpty {
                vertical(side.uppercased(), centreX: 0.04 * W, centreY: 0.38 * H, length: 0.55 * H, thickness: 0.026 * W,
                         font: pick(["AvenirNextCondensed-Heavy", "HelveticaNeue-Bold"]), fill: RGB8(0, 120, 150).cg, angle: CGFloat.pi / 2)
            }
            if !text.signature.isEmpty {
                line(text.signature, font: pick(["AvenirNext-Medium"]), rect: r(0.68, 0.932, 0.26, 0.024), ctx: ctx, fill: RGB8(26, 24, 60).cg)
            }
            ctx.setBlendMode(.normal)
        case .indie:
            line(text.tagline.uppercased(), font: pick(["AvenirNextCondensed-Heavy", "HelveticaNeue-Bold"]), rect: r(0.06, 0.874, 0.88, 0.044), ctx: ctx,
                 fill: RGB8(246, 238, 220).cg, tracking: W * 0.01)
            ctx.setBlendMode(.multiply)
            line(text.title.uppercased(), font: heavy, rect: r(0.05, 0.04, 0.9, 0.15), ctx: ctx, fill: RGB8(24, 80, 190).cg, tracking: W * 0.006)
            if !side.isEmpty {
                vertical(side.uppercased(), centreX: 0.958 * W, centreY: 0.5 * H, length: 0.5 * H, thickness: 0.026 * W,
                         font: pick(["AvenirNextCondensed-Heavy", "HelveticaNeue-Bold"]), fill: RGB8(24, 80, 190).cg, angle: -CGFloat.pi / 2)
            }
            if !text.signature.isEmpty {
                line(text.signature, font: pick(["AvenirNext-Medium"]), rect: r(0.06, 0.946, 0.4, 0.026), ctx: ctx, fill: RGB8(24, 80, 190).cg)
            }
            ctx.setBlendMode(.normal)
        case .character:
            let rounded = pick(["ArialRoundedMTBold", "MarkerFelt-Wide", "AvenirNext-Heavy"])
            let ink = RGB8(44, 26, 52).cg
            line(text.title.uppercased(), font: rounded, rect: r(0.06, 0.04, 0.88, 0.13), ctx: ctx, fill: RGB8(255, 255, 255).cg,
                 stroke: ink, strokeWidth: W * 0.012, shadow: RGB8(255, 92, 170).cg, shadowOffset: CGSize(width: W * 0.012, height: -W * 0.012), angle: -0.04)
            line(text.tagline, font: rounded, rect: r(0.14, 0.876, 0.72, 0.047), ctx: ctx, fill: ink)
            if !side.isEmpty {
                line(side, font: rounded, rect: r(0.1, 0.822, 0.8, 0.03), ctx: ctx, fill: RGB8(255, 255, 255).cg, stroke: ink, strokeWidth: W * 0.004)
            }
            if !text.signature.isEmpty {
                line(text.signature, font: rounded, rect: r(0.62, 0.95, 0.34, 0.035), ctx: ctx, fill: ink)
            }
        default:
            break
        }
    }
}
