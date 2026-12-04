import Foundation
import CoreML
import CoreImage
import CoreGraphics
import CoreVideo
import Vision
import Accelerate
import simd

/// Plain RGBA8 pixels (top-left origin), for fast frame warping on the CPU.
public struct Pixels: @unchecked Sendable {
    public let width: Int, height: Int
    public var data: [UInt8]
    public init(width: Int, height: Int, data: [UInt8]) { self.width = width; self.height = height; self.data = data }
    public init?(_ image: CGImage, width: Int? = nil, height: Int? = nil) {
        let w = width ?? image.width, h = height ?? image.height
        var d = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &d, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        self.init(width: w, height: h, data: d)
    }
    public var cgImage: CGImage? {
        var copy = data
        return copy.withUnsafeMutableBytes { buf -> CGImage? in
            CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }
    /// Bilinear sample at (x, y), clamped to the edges.
    @inline(__always) func sample(_ p: UnsafePointer<UInt8>, _ x: Float, _ y: Float, _ out: inout (Float, Float, Float, Float)) {
        let fx = min(max(x, 0), Float(width - 1)), fy = min(max(y, 0), Float(height - 1))
        let x0 = Int(fx), y0 = Int(fy), x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let ax = fx - Float(x0), ay = fy - Float(y0)
        let i00 = (y0 * width + x0) * 4, i10 = (y0 * width + x1) * 4, i01 = (y1 * width + x0) * 4, i11 = (y1 * width + x1) * 4
        func ch(_ c: Int) -> Float {
            let top = Float(p[i00 + c]) * (1 - ax) + Float(p[i10 + c]) * ax
            let bot = Float(p[i01 + c]) * (1 - ax) + Float(p[i11 + c]) * ax
            return top * (1 - ay) + bot * ay
        }
        out = (ch(0), ch(1), ch(2), ch(3))
    }
}

/// A single-channel float map (0…1), top-left origin.
public struct FloatMap: Sendable {
    public let width: Int, height: Int
    public var v: [Float]
    public init(width: Int, height: Int, v: [Float]) { self.width = width; self.height = height; self.v = v }
    @inline(__always) public func at(_ x: Float, _ y: Float) -> Float {
        let fx = min(max(x, 0), Float(width - 1)), fy = min(max(y, 0), Float(height - 1))
        let x0 = Int(fx), y0 = Int(fy), x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let ax = fx - Float(x0), ay = fy - Float(y0)
        let top = v[y0 * width + x0] * (1 - ax) + v[y0 * width + x1] * ax
        let bot = v[y1 * width + x0] * (1 - ax) + v[y1 * width + x1] * ax
        return top * (1 - ay) + bot * ay
    }
    /// Resized copy (bilinear).
    public func resized(_ w: Int, _ h: Int) -> FloatMap {
        var out = [Float](repeating: 0, count: w * h)
        let sx = Float(width) / Float(w), sy = Float(height) / Float(h)
        for y in 0..<h { for x in 0..<w { out[y * w + x] = at((Float(x) + 0.5) * sx - 0.5, (Float(y) + 0.5) * sy - 0.5) } }
        return FloatMap(width: w, height: h, v: out)
    }
    /// Box blur (radius r), a few passes ≈ Gaussian.
    public func blurred(_ r: Int, passes: Int = 2) -> FloatMap {
        guard r > 0 else { return self }
        var a = v, b = v
        for _ in 0..<passes {
            for y in 0..<height {
                var s: Float = 0
                for x in -r...r { s += a[y * width + min(max(x, 0), width - 1)] }
                for x in 0..<width {
                    b[y * width + x] = s / Float(2 * r + 1)
                    s += a[y * width + min(x + r + 1, width - 1)] - a[y * width + max(x - r, 0)]
                }
            }
            for x in 0..<width {
                var s: Float = 0
                for y in -r...r { s += b[min(max(y, 0), height - 1) * width + x] }
                for y in 0..<height {
                    a[y * width + x] = s / Float(2 * r + 1)
                    s += b[min(y + r + 1, height - 1) * width + x] - b[max(y - r, 0) * width + x]
                }
            }
        }
        return FloatMap(width: width, height: height, v: a)
    }
}

/// Relative depth from a single photo (Depth Anything V2, downloaded on first use). 1 = nearest.
public final class DepthEstimator: @unchecked Sendable {
    private let model: MLModel
    private let lock = NSLock()
    public init(compiledModelURL: URL, computeUnits: MLComputeUnits) throws {
        let cfg = MLModelConfiguration(); cfg.computeUnits = computeUnits
        model = try MLModel(contentsOf: compiledModelURL, configuration: cfg)
    }

    public func depth(_ image: CGImage) throws -> FloatMap {
        lock.lock(); defer { lock.unlock() }
        let desc = model.modelDescription
        guard let (inName, inFeat) = desc.inputDescriptionsByName.first(where: { $0.value.type == .image }),
              let c = inFeat.imageConstraint else { throw Inpainter.InpaintError.badImage }
        let opts: [MLFeatureValue.ImageOption: Any] = [:]
        let value = try MLFeatureValue(cgImage: image, pixelsWide: c.pixelsWide, pixelsHigh: c.pixelsHigh,
                                       pixelFormatType: c.pixelFormatType, options: opts)
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [inName: value]))
        var map: FloatMap?
        for name in out.featureNames {
            guard let f = out.featureValue(for: name) else { continue }
            if let pb = f.imageBufferValue { map = Self.map(from: pb); break }
            if let a = f.multiArrayValue { map = Self.map(from: a); break }
        }
        guard var m = map else { throw Inpainter.InpaintError.badImage }
        // Normalize to 0…1 using robust percentiles (larger = nearer, as the model outputs).
        let sorted = m.v.sorted()
        let lo = sorted[Int(Double(sorted.count) * 0.02)], hi = sorted[Int(Double(sorted.count) * 0.98)]
        let span = max(hi - lo, 1e-6)
        m.v = m.v.map { min(1, max(0, ($0 - lo) / span)) }
        return m
    }

    static func map(from pb: CVPixelBuffer) -> FloatMap? {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        var v = [Float](repeating: 0, count: w * h)
        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_OneComponent16Half:
            for y in 0..<h {
                let r = base.advanced(by: y * row).assumingMemoryBound(to: UInt16.self)
                for x in 0..<w { v[y * w + x] = halfToFloat(r[x]) }
            }
        case kCVPixelFormatType_OneComponent32Float:
            for y in 0..<h {
                let r = base.advanced(by: y * row).assumingMemoryBound(to: Float.self)
                for x in 0..<w { v[y * w + x] = r[x] }
            }
        case kCVPixelFormatType_OneComponent8:
            for y in 0..<h {
                let r = base.advanced(by: y * row).assumingMemoryBound(to: UInt8.self)
                for x in 0..<w { v[y * w + x] = Float(r[x]) }
            }
        default: return nil
        }
        return FloatMap(width: w, height: h, v: v)
    }

    static func map(from a: MLMultiArray) -> FloatMap? {
        let shape = a.shape.map(\.intValue)
        guard shape.count >= 2 else { return nil }
        let h = shape[shape.count - 2], w = shape[shape.count - 1]
        var v = [Float](repeating: 0, count: w * h)
        let n = w * h
        if a.dataType == .float32 {
            let p = a.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<n { v[i] = p[i] }
        } else if a.dataType == .float16 {
            let p = a.dataPointer.assumingMemoryBound(to: UInt16.self)
            for i in 0..<n { v[i] = halfToFloat(p[i]) }
        } else {
            for i in 0..<n { v[i] = a[i].floatValue }
        }
        return FloatMap(width: w, height: h, v: v)
    }
}

/// Short animations from photos: 3D motion, living-photo loops, morphs.
public enum Animator {
    public enum Motion: String, CaseIterable, Sendable {
        case zoomIn = "Push In", orbit = "Circle", sway = "Side to Side", rise = "Rise", dolly = "Dolly Zoom"
    }

    /// Frame size that keeps the aspect ratio with the longer side at most `maxSide` (even numbers, for video).
    public static func frameSize(_ w: Int, _ h: Int, maxSide: Int) -> (Int, Int) {
        let s = min(1, Double(maxSide) / Double(max(w, h)))
        return (max(2, Int(Double(w) * s) / 2 * 2), max(2, Int(Double(h) * s) / 2 * 2))
    }

    /// 3D-motion frames: near things move more than far things. `amount` ≈ 0…1.
    public static func parallax(_ src: Pixels, depth: FloatMap, motion: Motion, amount: Double, frames: Int,
                                frame: (Int, CGImage) -> Bool) {
        let W = src.width, H = src.height
        let d = depth.resized(W, H).blurred(max(1, W / 200))
        let cx = Float(W) / 2, cy = Float(H) / 2
        let A = Float(amount) * Float(max(W, H)) * 0.035
        var out = [UInt8](repeating: 255, count: W * H * 4)
        src.data.withUnsafeBufferPointer { sp in
            let p = sp.baseAddress!
            for f in 0..<frames {
                let t = Float(f) / Float(max(1, frames - 1))
                let ang = 2 * Float.pi * Float(f) / Float(frames)
                // Camera shift (pixels at depth 1) and zoom.
                var sx: Float = 0, sy: Float = 0, zoom: Float = 0, baseZoom: Float = 1.0 + 0.06 * Float(amount)
                switch motion {
                case .zoomIn: zoom = 0.10 * Float(amount) * t
                case .orbit: sx = A * cos(ang); sy = A * 0.6 * sin(ang)
                case .sway: sx = A * sin(ang)
                case .rise: sy = A * (1 - 2 * t)
                case .dolly: zoom = 0.12 * Float(amount) * t; baseZoom += -0.08 * Float(amount) * t
                }
                for y in 0..<H {
                    for x in 0..<W {
                        // Centre-scaled destination, then fixed-point solve for the source point.
                        let ux = cx + (Float(x) - cx) / baseZoom, uy = cy + (Float(y) - cy) / baseZoom
                        var qx = ux, qy = uy
                        for _ in 0..<3 {
                            let dz = d.at(qx, qy)
                            let z = 1 + zoom * dz
                            qx = cx + (ux - cx) / z - sx * dz
                            qy = cy + (uy - cy) / z - sy * dz
                        }
                        var c: (Float, Float, Float, Float) = (0, 0, 0, 0)
                        src.sample(p, qx, qy, &c)
                        let o = (y * W + x) * 4
                        out[o] = UInt8(c.0); out[o + 1] = UInt8(c.1); out[o + 2] = UInt8(c.2); out[o + 3] = 255
                    }
                }
                guard let img = Pixels(width: W, height: H, data: out).cgImage, frame(f, img) else { return }
            }
        }
    }

    /// A seamless loop where the painted area flows in `direction` (radians, 0 = right, π/2 = down)
    /// and the rest stays still. `mask` 0…1 at any size.
    public static func cinemagraph(_ src: Pixels, mask: FloatMap, direction: Double, speed: Double, frames: Int,
                                   frame: (Int, CGImage) -> Bool) {
        let W = src.width, H = src.height
        let m = mask.resized(W, H).blurred(max(2, W / 150))
        let L = Float(speed) * Float(max(W, H)) * 0.08   // flow length over one cycle
        let vx = Float(cos(direction)), vy = Float(sin(direction))
        var out = [UInt8](repeating: 255, count: W * H * 4)
        src.data.withUnsafeBufferPointer { sp in
            let p = sp.baseAddress!
            for f in 0..<frames {
                let ph = Float(f) / Float(frames)
                // Two copies half a cycle apart, crossfaded so the loop has no jump.
                let o1 = ph * L, o2 = (ph + 0.5).truncatingRemainder(dividingBy: 1) * L
                let w1 = 1 - abs(2 * ph - 1), w2 = 1 - w1
                for y in 0..<H {
                    for x in 0..<W {
                        let i = y * W + x, o = i * 4
                        let mk = m.v[i]
                        if mk < 0.003 {
                            out[o] = p[o]; out[o + 1] = p[o + 1]; out[o + 2] = p[o + 2]; out[o + 3] = 255
                            continue
                        }
                        var a: (Float, Float, Float, Float) = (0, 0, 0, 0), b = a
                        // Displacement fades towards the mask edge so the moving area doesn't tear.
                        src.sample(p, Float(x) - vx * o1 * mk, Float(y) - vy * o1 * mk, &a)
                        src.sample(p, Float(x) - vx * o2 * mk, Float(y) - vy * o2 * mk, &b)
                        let r = a.0 * w1 + b.0 * w2, g = a.1 * w1 + b.1 * w2, bl = a.2 * w1 + b.2 * w2
                        out[o] = UInt8(Float(p[o]) * (1 - mk) + r * mk)
                        out[o + 1] = UInt8(Float(p[o + 1]) * (1 - mk) + g * mk)
                        out[o + 2] = UInt8(Float(p[o + 2]) * (1 - mk) + bl * mk)
                        out[o + 3] = 255
                    }
                }
                guard let img = Pixels(width: W, height: H, data: out).cgImage, frame(f, img) else { return }
            }
        }
    }

    /// Optical flow from `a` to `b` (same size), in pixels at that size.
    public static func flow(_ a: CGImage, _ b: CGImage) throws -> (dx: FloatMap, dy: FloatMap) {
        let req = VNGenerateOpticalFlowRequest(targetedCGImage: b, options: [:])
        req.computationAccuracy = .high
        req.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
        try VNImageRequestHandler(cgImage: a, options: [:]).perform([req])
        guard let pb = req.results?.first?.pixelBuffer else { throw Inpainter.InpaintError.badImage }
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let base = CVPixelBufferGetBaseAddress(pb)!
        var dx = [Float](repeating: 0, count: w * h), dy = dx
        // Flow is in pixels of the flow buffer; scale to the image.
        let sx = Float(a.width) / Float(w), sy = Float(a.height) / Float(h)
        for y in 0..<h {
            let r = base.advanced(by: y * row).assumingMemoryBound(to: Float.self)
            for x in 0..<w { dx[y * w + x] = r[2 * x] * sx; dy[y * w + x] = r[2 * x + 1] * sy }
        }
        return (FloatMap(width: w, height: h, v: dx), FloatMap(width: w, height: h, v: dy))
    }

    /// A flow field from one overall alignment: where each pixel of `reference` is found in `moving`, minus its position.
    static func globalFlow(_ moving: CGImage, onto reference: CGImage, w: Int, h: Int) -> (dx: FloatMap, dy: FloatMap) {
        var dx = [Float](repeating: 0, count: w * h), dy = dx
        if let H = MergeTools.homography(moving, onto: reference) {
            // H maps moving → reference (bottom-left origin); we want reference → moving.
            let inv = simd_inverse(H)
            for y in 0..<h { for x in 0..<w {
                let v = inv * SIMD3<Float>(Float(x) + 0.5, Float(h - y) - 0.5, 1)
                let mx = v.x / v.z, my = Float(h) - v.y / v.z
                dx[y * w + x] = mx - (Float(x) + 0.5); dy[y * w + x] = my - (Float(y) + 0.5)
            } }
        }
        return (FloatMap(width: w, height: h, v: dx), FloatMap(width: w, height: h, v: dy))
    }

    /// Morph from `a` to `b`: both photos are bent along the motion between them and cross-faded.
    /// `b` is first fitted to `a`'s size.
    public static func morph(_ a: Pixels, _ b: Pixels, frames: Int, frame: (Int, CGImage) -> Bool) throws {
        let W = a.width, H = a.height
        guard let ca = a.cgImage, let cb = b.cgImage else { throw Inpainter.InpaintError.badImage }
        // Flow at a working size, both ways.
        let (fw, fh) = frameSize(W, H, maxSide: 640)
        guard let sa = Pixels(ca, width: fw, height: fh)?.cgImage, let sb = Pixels(cb, width: fw, height: fh)?.cgImage else { throw Inpainter.InpaintError.badImage }
        // Motion between the photos: Vision's optical flow, or (if that isn't available on this
        // Mac) one overall alignment, or nothing (a plain cross-fade).
        let fab: (dx: FloatMap, dy: FloatMap), fba: (dx: FloatMap, dy: FloatMap)
        if var f1 = try? flow(sa, sb), var f2 = try? flow(sb, sa), let pa = Pixels(sa), let pb = Pixels(sb) {
            // Make sure the flow points the way this code expects (a(x) ≈ b(x + F)).
            func err(_ f: (dx: FloatMap, dy: FloatMap), _ sign: Float, _ p: Pixels, _ q: Pixels) -> Float {
                var e: Float = 0
                q.data.withUnsafeBufferPointer { qp in
                    for y in stride(from: 4, to: fh - 4, by: 7) { for x in stride(from: 4, to: fw - 4, by: 7) {
                        var c: (Float, Float, Float, Float) = (0, 0, 0, 0)
                        let i = y * fw + x
                        let fx = Float(x) * Float(f.dx.width) / Float(fw), fy = Float(y) * Float(f.dx.height) / Float(fh)
                        q.sample(qp.baseAddress!, Float(x) + sign * f.dx.at(fx, fy), Float(y) + sign * f.dy.at(fx, fy), &c)
                        let o = i * 4
                        e += abs(Float(p.data[o]) - c.0) + abs(Float(p.data[o + 1]) - c.1) + abs(Float(p.data[o + 2]) - c.2)
                    } }
                }
                return e
            }
            if err(f1, -1, pa, pb) < err(f1, 1, pa, pb) {
                f1 = (FloatMap(width: f1.dx.width, height: f1.dx.height, v: f1.dx.v.map { -$0 }), FloatMap(width: f1.dy.width, height: f1.dy.height, v: f1.dy.v.map { -$0 }))
                f2 = (FloatMap(width: f2.dx.width, height: f2.dx.height, v: f2.dx.v.map { -$0 }), FloatMap(width: f2.dy.width, height: f2.dy.height, v: f2.dy.v.map { -$0 }))
            }
            fab = f1; fba = f2
        } else {
            fab = globalFlow(sb, onto: sa, w: fw, h: fh); fba = globalFlow(sa, onto: sb, w: fw, h: fh)
        }
        let k = Float(W) / Float(fw)
        let abx = fab.dx.resized(W, H).blurred(2), aby = fab.dy.resized(W, H).blurred(2)
        let bax = fba.dx.resized(W, H).blurred(2), bay = fba.dy.resized(W, H).blurred(2)
        var out = [UInt8](repeating: 255, count: W * H * 4)
        a.data.withUnsafeBufferPointer { ap in
            b.data.withUnsafeBufferPointer { bp in
                for f in 0..<frames {
                    let t = Float(f) / Float(max(1, frames - 1))
                    let e = t * t * (3 - 2 * t)                      // ease in and out
                    for y in 0..<H {
                        for x in 0..<W {
                            let i = y * W + x, o = i * 4
                            var ca4: (Float, Float, Float, Float) = (0, 0, 0, 0), cb4 = ca4
                            // Pixel in frame t came from a at x − t·flow(a→b), and from b at x − (1−t)·flow(b→a).
                            a.sample(ap.baseAddress!, Float(x) - e * abx.v[i] * k, Float(y) - e * aby.v[i] * k, &ca4)
                            b.sample(bp.baseAddress!, Float(x) - (1 - e) * bax.v[i] * k, Float(y) - (1 - e) * bay.v[i] * k, &cb4)
                            out[o] = UInt8(ca4.0 * (1 - e) + cb4.0 * e)
                            out[o + 1] = UInt8(ca4.1 * (1 - e) + cb4.1 * e)
                            out[o + 2] = UInt8(ca4.2 * (1 - e) + cb4.2 * e)
                            out[o + 3] = 255
                        }
                    }
                    guard let img = Pixels(width: W, height: H, data: out).cgImage, frame(f, img) else { return }
                }
            }
        }
    }
}

/// IEEE half → Float (Float16 isn't available on Intel Macs).
@inline(__always) func halfToFloat(_ h: UInt16) -> Float {
    let sign = UInt32(h & 0x8000) << 16
    let exp = Int((h >> 10) & 0x1F), frac = UInt32(h & 0x3FF)
    if exp == 0 {
        if frac == 0 { return Float(bitPattern: sign) }
        let f = Float(frac) / 1024 * pow(2, -14)
        return sign != 0 ? -f : f
    }
    if exp == 31 { return Float(bitPattern: sign | 0x7F80_0000 | (frac << 13)) }
    return Float(bitPattern: sign | (UInt32(exp - 15 + 127) << 23) | (frac << 13))
}
