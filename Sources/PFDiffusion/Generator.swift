import Foundation
import CoreML
import CoreGraphics
import Accelerate

/// Stable Diffusion 1.5 (Apple's Core ML conversion), run on this Mac. Used for filling an area
/// from a description, extending a photo, and restyling. Every result goes through the model's
/// safety checker; unsafe results are discarded.
@available(macOS 14.0, *)
public final class ImageGenerator: @unchecked Sendable {
    public struct Request: Sendable {
        public var prompt: String
        public var negativePrompt = "blurry, low quality, distorted, deformed, watermark, text, nsfw, nude"
        /// 512×512 starting picture.
        public var image: CGImage
        /// 512×512 grey mask: white = make new, black = keep. nil = change the whole picture.
        public var mask: CGImage?
        /// How far from the starting picture (0…1). Use 1 to fill a masked area.
        public var strength: Float = 1
        public var steps = 25
        public var guidance: Float = 7.5
        public var seed: UInt32 = 0
        public init(prompt: String, image: CGImage, mask: CGImage? = nil) { self.prompt = prompt; self.image = image; self.mask = mask }
    }

    public enum GenError: Error, LocalizedError {
        case unsafe, cancelled, badInput
        public var errorDescription: String? {
            switch self {
            case .unsafe: "The result was blocked by the safety check and has been discarded."
            case .cancelled: "Stopped."
            case .badInput: "This picture couldn't be prepared for the AI."
            }
        }
    }

    public static let side = 512
    /// Diagnostics only (self-test): called with a result the safety check rejected, before it's discarded.
    public var onRejected: ((CGImage) -> Void)?
    /// Diagnostics only (self-test): numbers about the run.
    public var debugLog: ((String) -> Void)?

    static func stats(_ a: MLShapedArray<Float32>) -> String { stats(a.scalars) }

    static func stats(_ v: [Float32]) -> String {
        let n = Float(v.count), m = v.reduce(0, +) / n
        let sd = (v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / n).squareRoot()
        let nan = v.filter { $0.isNaN }.count
        return String(format: "mean %.3f sd %.3f min %.2f max %.2f nan %d", m, sd, v.min() ?? 0, v.max() ?? 0, nan)
    }

    /// Diagnostics only: how a decoder model reacts to zeros and to noise.
    public static func probeDecoder(at url: URL, units: MLComputeUnits, log: (String) -> Void) {
        do {
            var rng: RandomSource = NumPyRandomSource(seed: 7)
            let noise = MLShapedArray<Float32>(scalars: (0..<(4 * 64 * 64)).map { _ in Float(rng.nextNormal(mean: 0, stdev: 1)) }, shape: [1, 4, 64, 64])
            let zeros = MLShapedArray<Float32>(repeating: 0, shape: [1, 4, 64, 64])
            let c = MLModelConfiguration(); c.computeUnits = units
            let m = try MLModel(contentsOf: url, configuration: c)
            let name = m.modelDescription.inputDescriptionsByName.keys.first!
            var line = "\(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent):"
            for (n, arr) in [("zeros", zeros), ("noise", noise)] {
                let r = try m.prediction(from: MLDictionaryFeatureProvider(dictionary: [name: MLMultiArray(arr)]))
                let o = r.featureValue(for: r.featureNames.first!)!.multiArrayValue!
                line += " \(n) → \(stats(MLShapedArray<Float32>(converting: o))) |"
            }
            log(line)
        } catch { log("\(url.path): \(error.localizedDescription)") }
    }

    /// Diagnostics only: encode then decode a 512×512 picture (should look like the input).
    public func roundTrip(_ image: CGImage) throws -> CGImage {
        lock.lock(); defer { lock.unlock() }
        var rng: RandomSource = NumPyRandomSource(seed: 1)
        encoderDebug = debugLog
        let z = try encoder.encode(image, scaleFactor: 0.18215, random: &rng)
        encoderDebug = nil
        debugLog?("latent \(z.shape): \(Self.stats(z))")
        // Which latent scale does the decoder actually want? (corner = sky, grass = lower area)
        func px(_ g: CGImage, _ x: Int, _ y: Int) -> String {
            var d = [UInt8](repeating: 0, count: 4)
            let c = CGContext(data: &d, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.draw(g, in: CGRect(x: -x, y: -(g.height - 1 - y), width: g.width, height: g.height))
            return "(\(d[0]),\(d[1]),\(d[2]))"
        }
        debugLog?("input corner \(px(image, 10, 10)) grass \(px(image, 256, 450))")
        for sf: Float in [0.18215, 0.5, 1, 0.05] {
            if let g = try decoder.decode([z], scaleFactor: sf).first {
                debugLog?("decode dividing latent by \(sf): corner \(px(g, 10, 10)) grass \(px(g, 256, 450))")
            }
        }
        // Raw decoder behaviour on several compute units: does the output react to the input at all?
        if let url = Optional(resourcesDir.appendingPathComponent("VAEDecoder.mlmodelc")) {
            var rng2: RandomSource = NumPyRandomSource(seed: 7)
            let noise = MLShapedArray<Float32>(scalars: (0..<(4 * 64 * 64)).map { _ in Float(rng2.nextNormal(mean: 0, stdev: 1)) }, shape: [1, 4, 64, 64])
            let zeros = MLShapedArray<Float32>(repeating: 0, shape: [1, 4, 64, 64])
            for (label, units) in [("cpu", MLComputeUnits.cpuOnly), ("gpu", .cpuAndGPU), ("all", .all)] {
                do {
                    let c = MLModelConfiguration(); c.computeUnits = units
                    let m = try MLModel(contentsOf: url, configuration: c)
                    let name = m.modelDescription.inputDescriptionsByName.keys.first!
                    let kinds = m.modelDescription.inputDescriptionsByName.values.compactMap { $0.multiArrayConstraint }.map { "\($0.shape) type \($0.dataType.rawValue)" }
                    var line = "decoder on \(label) [\(kinds.joined(separator: ","))]:"
                    for (n, arr) in [("zeros", zeros), ("noise", noise), ("our latent", z)] {
                        let r = try m.prediction(from: MLDictionaryFeatureProvider(dictionary: [name: MLMultiArray(arr)]))
                        let o = r.featureValue(for: r.featureNames.first!)!.multiArrayValue!
                        line += " \(n) → \(Self.stats(MLShapedArray<Float32>(converting: o)))  |"
                    }
                    debugLog?(line)
                } catch { debugLog?("decoder on \(label): \(error.localizedDescription)") }
            }
        }
        guard let img = try decoder.decode([z], scaleFactor: 0.18215).first else { throw GenError.badInput }
        return img
    }
    let textEncoder: TextEncoder
    let unet: Unet
    let decoder: Decoder
    let encoder: Encoder
    let safety: SafetyChecker
    private let lock = NSLock()
    private var resourcesDir = URL(fileURLWithPath: "/")

    /// `dir` holds TextEncoder/Unet/VAEDecoder/VAEEncoder/SafetyChecker .mlmodelc, merges.txt, vocab.json.
    public init(resourcesAt dir: URL, computeUnits: MLComputeUnits) throws {
        resourcesDir = dir
        let cfg = MLModelConfiguration(); cfg.computeUnits = computeUnits
        let tok = try BPETokenizer(mergesAt: dir.appendingPathComponent("merges.txt"), vocabularyAt: dir.appendingPathComponent("vocab.json"))
        textEncoder = TextEncoder(tokenizer: tok, modelAt: dir.appendingPathComponent("TextEncoder.mlmodelc"), configuration: cfg)
        unet = Unet(modelAt: dir.appendingPathComponent("Unet.mlmodelc"), configuration: cfg)
        // The VAE halves are 32-bit models converted by PhotoForge (tools/convert_vae.py): GPU, not Neural Engine.
        let vcfg = MLModelConfiguration(); vcfg.computeUnits = computeUnits == .cpuOnly ? .cpuOnly : .cpuAndGPU
        decoder = Decoder(modelAt: dir.appendingPathComponent("VAEDecoder.mlmodelc"), configuration: vcfg)
        encoder = Encoder(modelAt: dir.appendingPathComponent("VAEEncoder.mlmodelc"), configuration: vcfg)
        let safeCfg = MLModelConfiguration(); safeCfg.computeUnits = computeUnits == .cpuAndNeuralEngine ? .cpuAndGPU : computeUnits
        safety = SafetyChecker(modelAt: dir.appendingPathComponent("SafetyChecker.mlmodelc"), configuration: safeCfg)
    }

    /// Checks a finished picture (used for results made outside `generate`, too).
    public func isSafe(_ image: CGImage) throws -> Bool { try safety.isSafe(image) }

    public func unload() {
        textEncoder.unloadResources(); unet.unloadResources(); decoder.unloadResources(); encoder.unloadResources(); safety.unloadResources()
    }

    public func generate(_ r: Request, progress: (Double) -> Bool) throws -> CGImage {
        lock.lock(); defer { lock.unlock() }
        guard r.image.width == Self.side, r.image.height == Self.side else { throw GenError.badInput }
        // Text → hidden states, with the negative prompt for guidance.
        let pos = try textEncoder.encode(r.prompt), neg = try textEncoder.encode(r.negativePrompt)
        let hidden = Self.toHiddenStates(MLShapedArray<Float32>(concatenating: [neg, pos], alongAxis: 0))
        textEncoder.unloadResources()

        let scheduler = DPMSolverMultistepScheduler(stepCount: r.steps)
        var rng: RandomSource = NumPyRandomSource(seed: r.seed)
        let z0 = try encoder.encode(r.image, scaleFactor: 0.18215, random: &rng)
        let shape = z0.shape
        debugLog?("z0 \(shape): \(Self.stats(z0)); hidden \(hidden.shape): \(Self.stats(hidden)); unet batch \(unet.latentSampleShape)")
        let noise = MLShapedArray<Float32>(converting: rng.normalShapedArray(shape, mean: 0, stdev: 1))
        let strength = min(max(r.strength, 0.05), 1)
        var latents = scheduler.addNoise(originalSample: z0, noise: [noise], strength: strength)[0]
        let m = try r.mask.map { try Self.latentMask($0, width: shape[3], height: shape[2]) }
        let steps = scheduler.calculateTimesteps(strength: strength)
        guard progress(0) else { throw GenError.cancelled }

        var denoised = latents
        for (i, t) in steps.enumerated() {
            var eps: MLShapedArray<Float32>
            if unet.latentSampleShape[0] >= 2 {
                let batch = MLShapedArray<Float32>(concatenating: [latents, latents], alongAxis: 0)
                eps = try unet.predictNoise(latents: [batch], timeStep: t, hiddenStates: hidden)[0]
            } else {
                var h0 = MLShapedArray<Float32>(converting: hidden[0]); h0 = MLShapedArray(scalars: h0.scalars, shape: [1] + h0.shape)
                var h1 = MLShapedArray<Float32>(converting: hidden[1]); h1 = MLShapedArray(scalars: h1.scalars, shape: [1] + h1.shape)
                let u = try unet.predictNoise(latents: [latents], timeStep: t, hiddenStates: h0)[0]
                let c = try unet.predictNoise(latents: [latents], timeStep: t, hiddenStates: h1)[0]
                eps = MLShapedArray<Float32>(concatenating: [u, c], alongAxis: 0)
            }
            if i == 0 { debugLog?("t \(t) noise prediction \(eps.shape): \(Self.stats(eps))") }
            eps = Self.guidance(eps, r.guidance)
            latents = scheduler.step(output: eps, timeStep: t, sample: latents)
            denoised = scheduler.modelOutputs.last ?? latents
            if let m {
                // Keep the known area: put back the original, noised to the next step's level.
                if i + 1 < steps.count {
                    let a = scheduler.alphasCumProd[steps[i + 1]]
                    let known = Self.mix(z0, Float(a.squareRoot()), noise, Float((1 - a).squareRoot()))
                    latents = Self.blend(latents, known, mask: m)
                }
                denoised = Self.blend(denoised, z0, mask: m)
            }
            guard progress(Double(i + 1) / Double(steps.count + 1)) else { throw GenError.cancelled }
        }
        debugLog?("final latent: \(Self.stats(denoised))")
        guard let image = try decoder.decode([denoised], scaleFactor: 0.18215).first else { throw GenError.badInput }
        guard try safety.isSafe(image) else { onRejected?(image); throw GenError.unsafe }
        _ = progress(1)
        return image
    }

    // MARK: Helpers

    static func toHiddenStates(_ e: MLShapedArray<Float32>) -> MLShapedArray<Float32> {
        let s = e.shape
        var out = MLShapedArray<Float32>(repeating: 0, shape: [s[0], s[2], 1, s[1]])
        for a in 0..<s[0] { for b in 0..<s[1] { for c in 0..<s[2] { out[scalarAt: a, c, 0, b] = e[scalarAt: a, b, c] } } }
        return out
    }

    static func guidance(_ noise: MLShapedArray<Float32>, _ g: Float) -> MLShapedArray<Float32> {
        var shape = noise.shape; shape[0] = 1
        let s = noise.scalars, n = s.count / 2
        return MLShapedArray(scalars: (0..<n).map { s[$0] + g * (s[n + $0] - s[$0]) }, shape: shape)
    }

    static func mix(_ a: MLShapedArray<Float32>, _ wa: Float, _ b: MLShapedArray<Float32>, _ wb: Float) -> MLShapedArray<Float32> {
        let x = a.scalars, y = b.scalars
        return MLShapedArray(scalars: (0..<x.count).map { wa * x[$0] + wb * y[$0] }, shape: a.shape)
    }

    /// `new` where mask = 1, `known` where mask = 0. Mask is per latent pixel, shared by the 4 channels.
    static func blend(_ new: MLShapedArray<Float32>, _ known: MLShapedArray<Float32>, mask: [Float]) -> MLShapedArray<Float32> {
        let x = new.scalars, y = known.scalars, plane = mask.count
        return MLShapedArray(scalars: (0..<x.count).map { i in let m = mask[i % plane]; return m * x[i] + (1 - m) * y[i] }, shape: new.shape)
    }

    /// The mask at latent size (64×64), slightly grown so the new content blends in.
    static func latentMask(_ mask: CGImage, width: Int, height: Int) throws -> [Float] {
        var px = [UInt8](repeating: 0, count: width * height)
        guard let ctx = CGContext(data: &px, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw GenError.badInput }
        ctx.interpolationQuality = .medium
        ctx.draw(mask, in: CGRect(x: 0, y: 0, width: width, height: height))
        var m = px.map { Float($0) / 255 }
        // Grow by one latent pixel (8 photo pixels).
        var g = m
        for y in 0..<height { for x in 0..<width {
            var v = m[y * width + x]
            for dy in -1...1 { for dx in -1...1 {
                let xx = min(max(x + dx, 0), width - 1), yy = min(max(y + dy, 0), height - 1)
                v = max(v, m[yy * width + xx])
            } }
            g[y * width + x] = v > 0.15 ? 1 : v
        } }
        m = g
        return m
    }
}
