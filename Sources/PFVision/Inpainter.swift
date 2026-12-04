import Foundation
import CoreML
import CoreGraphics
import CoreImage
import CoreVideo

/// Removes what's painted in a mask by filling it in with an AI model (LaMa or MI-GAN), on this Mac.
///
/// The models work on 512×512 tiles, so — as IOPaint does — each painted area is cut out with a
/// margin of surrounding context, scaled to 512, filled, scaled back, and only the painted pixels
/// are replaced. Everything outside the mask stays exactly as it was.
public final class Inpainter: @unchecked Sendable {
    public let name: String
    private let model: MLModel
    private let lock = NSLock()
    static let tile = 512

    /// Where the model runs: on Intel Macs the processor (leaves the integrated GPU to the
    /// window, and avoids GPU precision issues); on Apple silicon CPU + GPU.
    public static var defaultComputeUnits: MLComputeUnits {
        #if arch(x86_64)
        .cpuOnly
        #else
        .cpuAndGPU
        #endif
    }

    public init(compiledModelURL url: URL, name: String, computeUnits: MLComputeUnits) throws {
        let cfg = MLModelConfiguration()
        cfg.computeUnits = computeUnits
        model = try MLModel(contentsOf: url, configuration: cfg)
        self.name = name
    }

    public enum InpaintError: Error, LocalizedError {
        case emptyMask, badImage
        public var errorDescription: String? {
            switch self {
            case .emptyMask: "Paint over what you want to remove first."
            case .badImage: "The photo couldn't be processed."
            }
        }
    }

    /// `mask`: same size as `image`, white (or any bright value) where things should be removed.
    public func inpaint(_ image: CGImage, mask: CGImage, progress: (@Sendable (Double) -> Void)? = nil) throws -> CGImage {
        let W = image.width, H = image.height
        guard let src = RGBA(image), let m = Gray(mask, width: W, height: H) else { throw InpaintError.badImage }
        let boxes = m.regions(margin: 128)
        guard !boxes.isEmpty else { throw InpaintError.emptyMask }
        var out = src
        for (i, box) in boxes.enumerated() {
            try fill(&out, mask: m, box: box)
            progress?(Double(i + 1) / Double(boxes.count))
        }
        guard let cg = out.cgImage() else { throw InpaintError.badImage }
        return cg
    }

    private func fill(_ img: inout RGBA, mask m: Gray, box: CGRect) throws {
        // The context area, scaled so its longer side is 512, placed on a 512×512 tile.
        let bx = Int(box.minX), by = Int(box.minY), bw = Int(box.width), bh = Int(box.height)
        let scale = min(1, Double(Self.tile) / Double(max(bw, bh)))
        let tw = max(1, Int((Double(bw) * scale).rounded())), th = max(1, Int((Double(bh) * scale).rounded()))
        guard let crop = img.cgImage(cropping: CGRect(x: bx, y: by, width: bw, height: bh)),
              let mcrop = m.cgImage(cropping: CGRect(x: bx, y: by, width: bw, height: bh)),
              let imgBuf = Self.pixelBuffer(crop, width: tw, height: th, gray: false),
              let maskBuf = Self.pixelBuffer(mcrop, width: tw, height: th, gray: true) else { throw InpaintError.badImage }
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "image": MLFeatureValue(pixelBuffer: imgBuf), "mask": MLFeatureValue(pixelBuffer: maskBuf)])
        lock.lock()
        let result = try model.prediction(from: provider)
        lock.unlock()
        guard let outBuf = result.featureValue(for: "output")?.imageBufferValue,
              let filled = Self.cgImage(outBuf, width: tw, height: th) else { throw InpaintError.badImage }
        // Back to full size, then replace only the painted pixels.
        guard let back = RGBA(filled, width: bw, height: bh) else { throw InpaintError.badImage }
        for y in 0..<bh {
            for x in 0..<bw {
                let a = m.value(bx + x, by + y)
                guard a > 0 else { continue }
                img.blend(x: bx + x, y: by + y, with: back, x2: x, y2: y, alpha: a)
            }
        }
    }

    /// Draws `image` into a `width`×`height` area at the top-left of a 512×512 buffer (rest black).
    static func pixelBuffer(_ image: CGImage, width: Int, height: Int, gray: Bool) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let fmt = gray ? kCVPixelFormatType_OneComponent8 : kCVPixelFormatType_32BGRA
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil, tile, tile, fmt, attrs, &pb) == kCVReturnSuccess, let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: tile, height: tile, bitsPerComponent: 8,
                            bytesPerRow: CVPixelBufferGetBytesPerRow(buf),
                            space: gray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: gray ? CGImageAlphaInfo.none.rawValue
                                             : CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let ctx else { return nil }
        ctx.setFillColor(gray ? CGColor(gray: 0, alpha: 1) : CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: tile, height: tile))
        ctx.interpolationQuality = .high
        // Core Graphics' origin is bottom-left: put the picture in the top-left corner.
        ctx.draw(image, in: CGRect(x: 0, y: tile - height, width: width, height: height))
        return buf
    }

    /// The top-left `width`×`height` part of a model output buffer.
    static func cgImage(_ buf: CVPixelBuffer, width: Int, height: Int) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: buf)
        let h = CGFloat(CVPixelBufferGetHeight(buf))
        let rect = CGRect(x: 0, y: h - CGFloat(height), width: CGFloat(width), height: CGFloat(height))
        return CIContext(options: [.workingColorSpace: NSNull()]).createCGImage(ci, from: rect)
    }
}

// MARK: - Small pixel helpers (8-bit, top-left origin)

struct RGBA {
    let width: Int, height: Int
    var data: [UInt8]

    init?(_ image: CGImage, width w: Int? = nil, height h: Int? = nil) {
        width = w ?? image.width; height = h ?? image.height
        data = [UInt8](repeating: 0, count: width * height * 4)
        let ok = data.withUnsafeMutableBytes { p -> Bool in
            guard let ctx = CGContext(data: p.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        if !ok { return nil }
    }

    mutating func blend(x: Int, y: Int, with o: RGBA, x2: Int, y2: Int, alpha: UInt8) {
        let i = (y * width + x) * 4, j = (y2 * o.width + x2) * 4
        let a = Int(alpha)
        for c in 0..<3 { data[i + c] = UInt8((Int(o.data[j + c]) * a + Int(data[i + c]) * (255 - a)) / 255) }
    }

    func cgImage(cropping r: CGRect? = nil) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(data) as CFData),
              let full = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                 space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return r.flatMap { full.cropping(to: $0) } ?? full
    }
}

struct Gray {
    let width: Int, height: Int
    var data: [UInt8]

    init?(_ image: CGImage, width w: Int, height h: Int) {
        width = w; height = h
        data = [UInt8](repeating: 0, count: w * h)
        let ok = data.withUnsafeMutableBytes { p -> Bool in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        if !ok { return nil }
        // Hard mask, grown slightly: the models do better with a little extra around the object.
        data = data.map { $0 > 127 ? 255 : 0 }
        dilate(3)
    }

    func value(_ x: Int, _ y: Int) -> UInt8 { data[y * width + x] }

    mutating func dilate(_ r: Int) {
        var out = data
        for y in 0..<height {
            for x in 0..<width where data[y * width + x] == 255 {
                for dy in -r...r { for dx in -r...r {
                    let xx = x + dx, yy = y + dy
                    if xx >= 0, yy >= 0, xx < width, yy < height { out[yy * width + xx] = 255 }
                } }
            }
        }
        data = out
    }

    /// Bounding boxes of painted areas (nearby areas merged), each grown by `margin` for context
    /// and clipped to the image. Top-left origin.
    func regions(margin: Int) -> [CGRect] {
        // Coarse grid scan keeps this fast on 24-megapixel photos.
        let cell = 16
        let gw = (width + cell - 1) / cell, gh = (height + cell - 1) / cell
        var grid = [Bool](repeating: false, count: gw * gh)
        for y in 0..<height { for x in 0..<width where data[y * width + x] > 0 { grid[(y / cell) * gw + x / cell] = true } }
        var seen = [Bool](repeating: false, count: gw * gh)
        var boxes: [CGRect] = []
        for start in 0..<(gw * gh) where grid[start] && !seen[start] {
            var stack = [start]; seen[start] = true
            var minX = gw, minY = gh, maxX = 0, maxY = 0
            while let c = stack.popLast() {
                let cx = c % gw, cy = c / gw
                minX = min(minX, cx); maxX = max(maxX, cx); minY = min(minY, cy); maxY = max(maxY, cy)
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nx = cx + dx, ny = cy + dy
                    guard nx >= 0, ny >= 0, nx < gw, ny < gh else { continue }
                    let n = ny * gw + nx
                    if grid[n] && !seen[n] { seen[n] = true; stack.append(n) }
                }
            }
            let r = CGRect(x: minX * cell, y: minY * cell, width: (maxX - minX + 1) * cell, height: (maxY - minY + 1) * cell)
            boxes.append(r.insetBy(dx: -CGFloat(margin), dy: -CGFloat(margin))
                .intersection(CGRect(x: 0, y: 0, width: width, height: height)).integral)
        }
        // Merge overlapping boxes.
        var merged = true
        while merged {
            merged = false
            outer: for i in boxes.indices { for j in boxes.indices where j > i && boxes[i].intersects(boxes[j]) {
                boxes[i] = boxes[i].union(boxes[j]); boxes.remove(at: j); merged = true; break outer
            } }
        }
        return boxes
    }

    func cgImage(cropping r: CGRect) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(data) as CFData),
              let full = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                                 space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                                 provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return full.cropping(to: r)
    }
}
