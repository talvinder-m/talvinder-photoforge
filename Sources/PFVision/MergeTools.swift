import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import Vision
import simd

/// Combining several photos into one: panorama, HDR (exposure fusion) and the best group shot.
/// Alignment uses Vision's image registration; everything runs on this Mac with no download.
public enum MergeTools {
    public enum MergeError: Error, LocalizedError {
        case tooFew, noOverlap
        public var errorDescription: String? {
            switch self {
            case .tooFew: "Choose at least two photos."
            case .noOverlap: "These photos don't overlap enough to be joined. Use shots taken one after another, overlapping by about a third."
            }
        }
    }

    /// Homography mapping `moving` onto `reference` (both CI coordinates of their own images).
    /// Registration runs on copies at most `maxSide` pixels across; the result is scaled to full size.
    public static func homography(_ moving: CGImage, onto reference: CGImage, maxSide: CGFloat = 1200) -> simd_float3x3? {
        func scaled(_ img: CGImage) -> (CGImage, Float) {
            let s = min(1, maxSide / CGFloat(max(img.width, img.height)))
            guard s < 1 else { return (img, 1) }
            let w = Int(CGFloat(img.width) * s), h = Int(CGFloat(img.height) * s)
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return (ctx.makeImage()!, Float(s))
        }
        let (r, rs) = scaled(reference), (m, ms) = scaled(moving)
        let req = VNHomographicImageRegistrationRequest(targetedCGImage: m, options: [:])
        guard (try? VNImageRequestHandler(cgImage: r, options: [:]).perform([req])) != nil,
              let obs = req.results?.first as? VNImageHomographicAlignmentObservation else { return nil }
        // Vision: maps target (moving) pixel coords → reference pixel coords, origin bottom-left, at the scaled size.
        var M = obs.warpTransform
        // Photos give nearly affine homographies: the perspective terms are tiny. If they aren't,
        // the matrix came in the other (row-major) layout.
        if abs(M[0][2]) + abs(M[1][2]) > abs(M[2][0]) + abs(M[2][1]) { M = M.transpose }
        let S = simd_float3x3(diagonal: SIMD3(1 / ms, 1 / ms, 1)), Sr = simd_float3x3(diagonal: SIMD3(rs, rs, 1))
        return simd_inverse(Sr) * M * simd_inverse(S)
    }

    /// Alignment for photos that may be far apart (panorama neighbours, morph pairs): the shift
    /// from phase correlation, then Vision's homography on the pre-shifted photo for the rest.
    /// CI coordinates (bottom-left origin), mapping `moving` onto `reference`.
    public static func alignment(_ moving: CGImage, onto reference: CGImage) -> simd_float3x3? {
        guard let sh = PhaseCorrelation.shift(moving, onto: reference) else { return nil }
        // Top-left shift → CI (bottom-left): y flips, and the two heights can differ.
        let tx = Float(sh.dx), ty = Float(Double(reference.height) - Double(moving.height) - sh.dy)
        let T = simd_float3x3(columns: (SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(tx, ty, 1)))
        // Refine on the overlap: shift the moving photo into the reference's frame first.
        let shifted = CIImage(cgImage: moving).transformed(by: CGAffineTransform(translationX: CGFloat(tx), y: CGFloat(ty)))
            .cropped(to: CGRect(x: 0, y: 0, width: reference.width, height: reference.height))
        let bg = CIImage(cgImage: reference).applyingGaussianBlur(sigma: 30).cropped(to: CGRect(x: 0, y: 0, width: reference.width, height: reference.height))
        let ctx = CIContext(options: [.useSoftwareRenderer: false])
        if let cg = ctx.createCGImage(shifted.composited(over: bg), from: bg.extent), let R = homography(cg, onto: reference) {
            // Accept the refinement only if it's a small correction.
            let c = R * SIMD3<Float>(Float(reference.width) / 2, Float(reference.height) / 2, 1)
            let moved = hypot(c.x / c.z - Float(reference.width) / 2, c.y / c.z - Float(reference.height) / 2)
            if moved < Float(max(reference.width, reference.height)) * 0.05, abs(R[0][2]) + abs(R[1][2]) < 1e-3 { return R * T }
        }
        return T
    }

    /// Applies a homography (CI coordinates) to an image.
    public static func warp(_ image: CIImage, _ H: simd_float3x3) -> CIImage {
        let e = image.extent
        func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let v = H * SIMD3<Float>(Float(x), Float(y), 1)
            return CGPoint(x: CGFloat(v.x / v.z), y: CGFloat(v.y / v.z))
        }
        let f = CIFilter.perspectiveTransform()
        f.inputImage = image
        f.topLeft = map(e.minX, e.maxY); f.topRight = map(e.maxX, e.maxY)
        f.bottomLeft = map(e.minX, e.minY); f.bottomRight = map(e.maxX, e.minY)
        return f.outputImage ?? image
    }

    /// A white rectangle the size of `extent`, fading to transparent over `feather` pixels at the edges.
    static func featherMask(_ extent: CGRect, feather: CGFloat) -> CIImage {
        let inner = extent.insetBy(dx: feather, dy: feather)
        let white = CIImage(color: .white).cropped(to: inner)
        return white.applyingGaussianBlur(sigma: Double(feather) / 2.5).cropped(to: extent)
    }

    // MARK: Panorama

    /// Where `moving` sits relative to `reference` (centre offset in reference pixels), if the two
    /// overlap convincingly.
    static func offset(_ moving: CGImage, from reference: CGImage) -> CGPoint? {
        guard let h = alignment(moving, onto: reference) else { return nil }
        let W = Float(moving.width), H = Float(moving.height)
        let pts = [SIMD3<Float>(0, 0, 1), SIMD3(W, 0, 1), SIMD3(0, H, 1), SIMD3(W, H, 1), SIMD3(W / 2, H / 2, 1)].map { h * $0 }
        guard pts.allSatisfy({ abs($0.z) > 1e-4 }) else { return nil }
        let q = pts.map { CGPoint(x: CGFloat($0.x / $0.z), y: CGFloat($0.y / $0.z)) }
        // Sane shape: about the same size, and overlapping the reference by at least a tenth.
        let w = max(q[1].x, q[3].x) - min(q[0].x, q[2].x), hh = max(q[2].y, q[3].y) - min(q[0].y, q[1].y)
        guard w > CGFloat(W) * 0.6, w < CGFloat(W) * 1.6, hh > CGFloat(H) * 0.6, hh < CGFloat(H) * 1.6 else { return nil }
        let box = CGRect(x: min(q[0].x, q[2].x), y: min(q[0].y, q[1].y), width: w, height: hh)
        let overlap = box.intersection(CGRect(x: 0, y: 0, width: reference.width, height: reference.height))
        guard !overlap.isNull, overlap.width * overlap.height > CGFloat(reference.width * reference.height) * 0.1 else { return nil }
        return CGPoint(x: q[4].x - CGFloat(reference.width) / 2, y: q[4].y - CGFloat(reference.height) / 2)
    }

    /// Puts shots in left-to-right (or bottom-to-top) order, whatever order they were chosen in.
    public static func order(_ images: [CGImage]) -> [CGImage] {
        let n = images.count
        guard n >= 2 else { return images }
        // Positions relative to the first photo, found through overlapping pairs.
        var pos: [CGPoint?] = Array(repeating: nil, count: n)
        pos[0] = .zero
        var frontier = [0]
        while let i = frontier.popLast() {
            for j in 0..<n where pos[j] == nil {
                if let d = offset(images[j], from: images[i]) {
                    pos[j] = CGPoint(x: pos[i]!.x + d.x, y: pos[i]!.y + d.y)
                    frontier.append(j)
                }
            }
        }
        guard pos.allSatisfy({ $0 != nil }) else { return images }
        let p = pos.map { $0! }
        let spreadX = (p.map(\.x).max()! - p.map(\.x).min()!), spreadY = (p.map(\.y).max()! - p.map(\.y).min()!)
        let idx = (0..<n).sorted { spreadX >= spreadY ? p[$0].x < p[$1].x : p[$0].y < p[$1].y }
        return idx.map { images[$0] }
    }

    /// Joins overlapping photos into one wide picture. The middle photo stays straight; the
    /// others are bent to meet it, and seams are blended softly. `crop` trims ragged edges.
    public static func panorama(_ images: [CGImage], crop: Bool = true) throws -> CIImage {
        guard images.count >= 2 else { throw MergeError.tooFew }
        let images = order(images)
        let mid = images.count / 2
        var H = [simd_float3x3](repeating: matrix_identity_float3x3, count: images.count)
        // Chain neighbours towards the middle.
        for i in stride(from: mid - 1, through: 0, by: -1) {
            guard let h = alignment(images[i], onto: images[i + 1]) else { throw MergeError.noOverlap }
            H[i] = H[i + 1] * h
        }
        if mid + 1 < images.count {
            for i in (mid + 1)..<images.count {
                guard let h = alignment(images[i], onto: images[i - 1]) else { throw MergeError.noOverlap }
                H[i] = H[i - 1] * h
            }
        }
        // Reject wild results (registration failure shows up as huge stretches).
        for (i, h) in H.enumerated() where i != mid {
            let w = warp(CIImage(cgImage: images[i]), h).extent
            if w.width > CGFloat(images[i].width) * 4 || w.height > CGFloat(images[i].height) * 4 || w.isInfinite { throw MergeError.noOverlap }
        }
        // Paint from the outside in, so the middle photo ends on top; soft edges hide seams.
        let order = Array(0..<images.count).sorted { abs($0 - mid) > abs($1 - mid) }
        var canvas: CIImage = CIImage.empty()
        var union = CGRect.null
        for i in order {
            let src = CIImage(cgImage: images[i])
            let feather = CGFloat(min(images[i].width, images[i].height)) * 0.06
            let warped = warp(src, H[i]), mask = warp(featherMask(src.extent, feather: feather), H[i])
            union = union.union(warped.extent)
            let f = CIFilter.blendWithMask()
            f.inputImage = warped; f.backgroundImage = canvas; f.maskImage = mask
            canvas = f.outputImage ?? canvas
        }
        var result = canvas.cropped(to: union.integral)
        if crop {
            // The largest band every photo covers vertically, across the full width.
            var top = union.maxY, bottom = union.minY
            for i in images.indices {
                let e = CIImage(cgImage: images[i]).extent
                let corners = [CGPoint(x: e.minX, y: e.minY), CGPoint(x: e.maxX, y: e.minY), CGPoint(x: e.minX, y: e.maxY), CGPoint(x: e.maxX, y: e.maxY)]
                    .map { p -> CGPoint in let v = H[i] * SIMD3<Float>(Float(p.x), Float(p.y), 1); return CGPoint(x: CGFloat(v.x / v.z), y: CGFloat(v.y / v.z)) }
                top = min(top, min(corners[2].y, corners[3].y)); bottom = max(bottom, max(corners[0].y, corners[1].y))
            }
            let first = H.indices.min()!, last = H.indices.max()!
            func xs(_ i: Int) -> [CGFloat] {
                let e = CIImage(cgImage: images[i]).extent
                return [CGPoint(x: e.minX, y: e.minY), CGPoint(x: e.minX, y: e.maxY), CGPoint(x: e.maxX, y: e.minY), CGPoint(x: e.maxX, y: e.maxY)]
                    .map { p in let v = H[i] * SIMD3<Float>(Float(p.x), Float(p.y), 1); return CGFloat(v.x / v.z) }
            }
            let left = max(xs(first)[0], xs(first)[1]), right = min(xs(last)[2], xs(last)[3])
            let band = CGRect(x: left, y: bottom, width: right - left, height: top - bottom).integral
            if band.width > union.width * 0.5, band.height > union.height * 0.4 { result = result.cropped(to: band) }
        }
        return result.transformed(by: CGAffineTransform(translationX: -result.extent.minX, y: -result.extent.minY))
    }

    // MARK: HDR (exposure fusion)

    /// Merges bracketed shots (dark, normal, bright) into one photo with detail in shadows and
    /// highlights (Mertens exposure fusion: each pixel favours the shots where it's well exposed,
    /// colourful and sharp). Photos are aligned first, so hand-held brackets work.
    public static func fuseExposures(_ images: [CGImage], context: CIContext, maxSide: CGFloat = 4000) throws -> CIImage {
        guard images.count >= 2 else { throw MergeError.tooFew }
        let ref = images.count / 2
        let refCI = CIImage(cgImage: images[ref])
        let s = min(1, maxSide / max(refCI.extent.width, refCI.extent.height))
        let W = Int(refCI.extent.width * s), Hh = Int(refCI.extent.height * s)
        var layers: [[Float]] = []
        for (i, img) in images.enumerated() {
            var ci = CIImage(cgImage: img)
            if i != ref, let h = homography(img, onto: images[ref]) { ci = warp(ci, h) }
            ci = ci.cropped(to: refCI.extent).transformed(by: CGAffineTransform(scaleX: s, y: s))
            var px = [Float](repeating: 0, count: W * Hh * 4)
            context.render(ci, toBitmap: &px, rowBytes: W * 16, bounds: CGRect(x: 0, y: 0, width: W, height: Hh), format: .RGBAf,
                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            layers.append(px)
        }
        // Weights at a quarter size, smoothed, so blending is free of hard edges.
        let q = 4, w4 = max(1, W / q), h4 = max(1, Hh / q)
        var weights = [[Float]](repeating: [Float](repeating: 0, count: w4 * h4), count: layers.count)
        for (k, px) in layers.enumerated() {
            for y in 0..<h4 { for x in 0..<w4 {
                let i = ((y * q) * W + x * q) * 4
                let r = px[i], g = px[i + 1], b = px[i + 2]
                let mean = (r + g + b) / 3
                let sat = sqrt(((r - mean) * (r - mean) + (g - mean) * (g - mean) + (b - mean) * (b - mean)) / 3)
                func wellExposed(_ v: Float) -> Float { exp(-((v - 0.5) * (v - 0.5)) / 0.08) }
                let exposure = wellExposed(r) * wellExposed(g) * wellExposed(b)
                // Local contrast: difference to the neighbour 1 step right and down.
                let j = min(i + q * 4, px.count - 4), jd = min(i + q * W * 4, px.count - 4)
                let lum = 0.299 * r + 0.587 * g + 0.114 * b
                let lr = 0.299 * px[j] + 0.587 * px[j + 1] + 0.114 * px[j + 2]
                let ld = 0.299 * px[jd] + 0.587 * px[jd + 1] + 0.114 * px[jd + 2]
                let contrast = abs(lum - lr) + abs(lum - ld)
                weights[k][y * w4 + x] = (0.02 + contrast * 4) * (0.05 + sat) * (0.001 + exposure)
            } }
        }
        // Normalise and blur weights (box blur, 3 passes ≈ Gaussian).
        for i in 0..<(w4 * h4) {
            let sum = weights.reduce(Float(0)) { $0 + $1[i] }
            for k in weights.indices { weights[k][i] = sum > 0 ? weights[k][i] / sum : 1 / Float(weights.count) }
        }
        let radius = max(2, w4 / 60)
        for k in weights.indices { for _ in 0..<3 { weights[k] = boxBlur(weights[k], w4, h4, radius) } }
        var out = [Float](repeating: 0, count: W * Hh * 4)
        for y in 0..<Hh { for x in 0..<W {
            let wi = min(h4 - 1, y / q) * w4 + min(w4 - 1, x / q)
            let i = (y * W + x) * 4
            var r: Float = 0, g: Float = 0, b: Float = 0, total: Float = 0
            for k in layers.indices {
                let w = weights[k][wi]
                r += w * layers[k][i]; g += w * layers[k][i + 1]; b += w * layers[k][i + 2]; total += w
            }
            out[i] = r / total; out[i + 1] = g / total; out[i + 2] = b / total; out[i + 3] = 1
        } }
        let img = CIImage(bitmapData: Data(bytes: out, count: out.count * 4), bytesPerRow: W * 16, size: CGSize(width: W, height: Hh),
                          format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        // Rendering and reading back must agree on row order.
        return Colorizer.rendersTopDown(context) ? img
            : img.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(Hh)))
    }

    static func boxBlur(_ a: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] {
        var tmp = [Float](repeating: 0, count: a.count), out = tmp
        for y in 0..<h {
            var acc: Float = 0
            for x in -r...r { acc += a[y * w + min(w - 1, max(0, x))] }
            for x in 0..<w {
                tmp[y * w + x] = acc / Float(2 * r + 1)
                acc += a[y * w + min(w - 1, x + r + 1)] - a[y * w + max(0, x - r)]
            }
        }
        for x in 0..<w {
            var acc: Float = 0
            for y in -r...r { acc += tmp[min(h - 1, max(0, y)) * w + x] }
            for y in 0..<h {
                out[y * w + x] = acc / Float(2 * r + 1)
                acc += tmp[min(h - 1, y + r + 1) * w + x] - tmp[max(0, y - r) * w + x]
            }
        }
        return out
    }

    // MARK: Best group shot

    public struct GroupFace: Sendable {
        /// Face box in the reference photo (CI coordinates, enlarged to include hair and chin).
        public let box: CGRect
        /// Quality of this face in each photo (Vision face capture quality, 0…1; −1 = not found).
        public let quality: [Float]
        /// Photo chosen for this face.
        public var chosen: Int
    }

    /// Aligns a burst to its middle shot and, for every face, finds the photo where it looks best
    /// (eyes open, sharp, facing the camera — Vision's face capture quality).
    public static func analyseGroup(_ images: [CGImage]) throws -> (aligned: [CIImage], faces: [GroupFace], reference: Int) {
        guard images.count >= 2 else { throw MergeError.tooFew }
        let ref = images.count / 2
        let refCI = CIImage(cgImage: images[ref])
        var aligned: [CIImage] = []
        for (i, img) in images.enumerated() {
            if i == ref { aligned.append(refCI); continue }
            guard let h = homography(img, onto: images[ref]) else { throw MergeError.noOverlap }
            aligned.append(warp(CIImage(cgImage: img), h).cropped(to: refCI.extent))
        }
        let ctx = CIContext()
        let detect = VNDetectFaceRectanglesRequest()
        try VNImageRequestHandler(cgImage: images[ref], options: [:]).perform([detect])
        let W = refCI.extent.width, H = refCI.extent.height
        var faces: [GroupFace] = []
        let alignedCG = aligned.map { ctx.createCGImage($0, from: refCI.extent) }
        for f in detect.results ?? [] {
            let b = f.boundingBox
            let box = CGRect(x: b.minX * W, y: b.minY * H, width: b.width * W, height: b.height * H)
            var q: [Float] = []
            for cg in alignedCG {
                guard let cg else { q.append(-1); continue }
                let obs = VNFaceObservation(boundingBox: b)
                let req = VNDetectFaceCaptureQualityRequest()
                req.inputFaceObservations = [obs]
                try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
                q.append(req.results?.first?.faceCaptureQuality ?? -1)
            }
            let best = q.indices.max { q[$0] < q[$1] } ?? ref
            faces.append(GroupFace(box: box.insetBy(dx: -box.width * 0.35, dy: -box.height * 0.45), quality: q, chosen: best))
        }
        return (aligned, faces, ref)
    }

    /// The reference photo with each face taken from its chosen photo (soft oval blend).
    public static func composeGroup(_ aligned: [CIImage], faces: [GroupFace], reference: Int) -> CIImage {
        var out = aligned[reference]
        for f in faces where f.chosen != reference && aligned.indices.contains(f.chosen) {
            let c = CIVector(x: f.box.midX, y: f.box.midY)
            let r = min(f.box.width, f.box.height) / 2
            let mask = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": c, "inputRadius0": r * 0.7, "inputRadius1": r, "inputColor0": CIColor.white, "inputColor1": CIColor.black])!
                .outputImage!.transformed(by: CGAffineTransform(translationX: -f.box.midX, y: -f.box.midY)
                    .concatenating(CGAffineTransform(scaleX: f.box.width / (2 * r), y: f.box.height / (2 * r)))
                    .concatenating(CGAffineTransform(translationX: f.box.midX, y: f.box.midY)))
                .cropped(to: aligned[reference].extent)
            let b = CIFilter.blendWithMask()
            b.inputImage = aligned[f.chosen]; b.backgroundImage = out; b.maskImage = mask
            out = (b.outputImage ?? out).cropped(to: aligned[reference].extent)
        }
        return out
    }
}
