import Foundation
import Accelerate
import CoreGraphics
import simd

/// Finds how far one photo is shifted from another, even when they only partly overlap
/// (panorama shots, morph pairs), using phase correlation on small grey copies.
public enum PhaseCorrelation {
    struct Gray { let w: Int, h: Int; var v: [Float] }

    static func gray(_ img: CGImage, width: Int, height: Int) -> Gray? {
        var px = [UInt8](repeating: 0, count: width * height)
        guard let ctx = CGContext(data: &px, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
        return Gray(w: width, h: height, v: px.map { Float($0) / 255 })
    }

    /// 2-D FFT of an N×M real grid (N, M powers of two), in place on split complex arrays.
    static func fft(_ re: inout [Float], _ im: inout [Float], log2w: Int, log2h: Int, inverse: Bool) {
        guard let setup = vDSP_create_fftsetup(vDSP_Length(max(log2w, log2h)), FFTRadix(kFFTRadix2)) else { return }
        defer { vDSP_destroy_fftsetup(setup) }
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var s = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft2d_zip(setup, &s, 1, 0, vDSP_Length(log2w), vDSP_Length(log2h), inverse ? FFTDirection(FFT_INVERSE) : FFTDirection(FFT_FORWARD))
            }
        }
    }

    /// Shift (dx, dy) in pixels of `moving` relative to `reference`, in top-left image coordinates
    /// at full size: content at (x, y) in `moving` is at (x + dx, y + dy) in `reference`.
    /// Returns nil when no convincing match is found.
    public static func shift(_ moving: CGImage, onto reference: CGImage) -> (dx: Double, dy: Double, score: Double)? {
        // Work size: both images on the same scale, padded into a power-of-two grid twice as big.
        let side = 256
        let s = Double(side) / Double(max(reference.width, reference.height, moving.width, moving.height))
        let rw = max(8, Int(Double(reference.width) * s)), rh = max(8, Int(Double(reference.height) * s))
        let mw = max(8, Int(Double(moving.width) * s)), mh = max(8, Int(Double(moving.height) * s))
        guard let a = gray(reference, width: rw, height: rh), let b = gray(moving, width: mw, height: mh) else { return nil }
        let N = 512, log2N = 9, n = N * N
        func padded(_ g: Gray) -> [Float] {
            let mean = g.v.reduce(0, +) / Float(g.v.count)
            var out = [Float](repeating: 0, count: n)
            for y in 0..<g.h { for x in 0..<g.w {
                // Gentle taper at the borders so the image edges don't dominate.
                let tx = min(1, Float(min(x, g.w - 1 - x)) / 8), ty = min(1, Float(min(y, g.h - 1 - y)) / 8)
                out[y * N + x] = (g.v[y * g.w + x] - mean) * tx * ty
            } }
            return out
        }
        var ar = padded(a), ai = [Float](repeating: 0, count: n)
        var br = padded(b), bi = [Float](repeating: 0, count: n)
        fft(&ar, &ai, log2w: log2N, log2h: log2N, inverse: false)
        fft(&br, &bi, log2w: log2N, log2h: log2N, inverse: false)
        // Cross-power spectrum R = A · conj(B) / |A · conj(B)|
        var cr = [Float](repeating: 0, count: n), ci = [Float](repeating: 0, count: n)
        for k in 0..<n {
            let re = ar[k] * br[k] + ai[k] * bi[k], im = ai[k] * br[k] - ar[k] * bi[k]
            let mag = max(1e-6, (re * re + im * im).squareRoot())
            cr[k] = re / mag; ci[k] = im / mag
        }
        fft(&cr, &ci, log2w: log2N, log2h: log2N, inverse: true)
        // Best few peaks, then the one whose overlap actually matches best.
        var peaks: [(Int, Float)] = []
        for k in 0..<n {
            let v = cr[k]
            if peaks.count < 6 || v > peaks.last!.1 {
                peaks.append((k, v)); peaks.sort { $0.1 > $1.1 }
                if peaks.count > 6 { peaks.removeLast() }
            }
        }
        var best: (dx: Int, dy: Int, score: Double)?
        for (k, _) in peaks {
            var dx = k % N, dy = k / N
            if dx > N / 2 { dx -= N }
            if dy > N / 2 { dy -= N }
            // Overlap check: normalized correlation where both images have content.
            var sa: Double = 0, sb: Double = 0, saa: Double = 0, sbb: Double = 0, sab: Double = 0, cnt: Double = 0
            for y in stride(from: 0, to: b.h, by: 2) {
                let ry = y + dy
                guard ry >= 0, ry < a.h else { continue }
                for x in stride(from: 0, to: b.w, by: 2) {
                    let rx = x + dx
                    guard rx >= 0, rx < a.w else { continue }
                    let va = Double(a.v[ry * a.w + rx]), vb = Double(b.v[y * b.w + x])
                    sa += va; sb += vb; saa += va * va; sbb += vb * vb; sab += va * vb; cnt += 1
                }
            }
            // Need a real overlap (at least ~8% of the smaller picture).
            guard cnt > Double(b.w * b.h) / 4 * 0.08 else { continue }
            let cov = sab / cnt - (sa / cnt) * (sb / cnt)
            let va = saa / cnt - (sa / cnt) * (sa / cnt), vb = sbb / cnt - (sb / cnt) * (sb / cnt)
            let ncc = cov / max(1e-9, (va * vb).squareRoot())
            if best == nil || ncc > best!.score { best = (dx, dy, ncc) }
        }
        guard let b0 = best, b0.score > 0.5 else { return nil }
        return (Double(b0.dx) / s, Double(b0.dy) / s, b0.score)
    }
}
