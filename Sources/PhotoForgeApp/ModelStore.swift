import Foundation
import CryptoKit
import CoreML
import PFCore
import PFVision

/// AI models that are downloaded the first time a feature needs them (from this project's
/// "models-v1" GitHub release), checked against their SHA-256, and kept in
/// ~/Library/Application Support/PhotoForge/Models. After that they work offline.
@MainActor
@Observable
final class ModelStore {
    nonisolated static let releaseBase = URL(string: "https://github.com/talvinder-m/talvinder-photoforge/releases/download/models-v1/")!

    struct Entry: Codable, Sendable {
        var file: String
        var sha256: String
        var bytes: Int
        var revision: Int
        var feature: String?
        var license: String?
        var source: String?
        var quality: Int?
    }
    struct Manifest: Codable, Sendable { var version: Int; var models: [String: Entry] }

    enum State: Equatable {
        case unknown, notInstalled, downloading(Double), installing, installed, failed(String)
    }

    var states: [String: State] = [:]
    var manifest: Manifest?
    let directory: URL

    init(directory: URL = AppModel.supportDir.appendingPathComponent("Models", isDirectory: true)) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in Self.known { states[name] = isInstalled(name) ? .installed : .unknown }
    }

    /// Models the app knows how to use, best first.
    static let known = ["LaMaInpaint", "MIGANInpaint", "GFPGANFace", "Colorize", "DepthAnything"]
    static let titles = ["LaMaInpaint": "Object removal — best quality (LaMa)",
                         "MIGANInpaint": "Object removal — fast (MI-GAN)",
                         "GFPGANFace": "Face restoration (GFPGAN)",
                         "Colorize": "Colourise black-and-white photos",
                         "DepthAnything": "3D motion — depth (Depth Anything V2)"]

    func url(_ name: String) -> URL { directory.appendingPathComponent("\(name).mlmodelc") }
    func isInstalled(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).appendingPathComponent("coremldata.bin").path) }

    /// Size on disk of the installed models.
    var installedBytes: Int {
        Self.known.filter(isInstalled).reduce(0) { total, name in
            let e = FileManager.default.enumerator(at: url(name), includingPropertiesForKeys: [.fileSizeKey])
            var n = 0
            while let f = e?.nextObject() as? URL { n += (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
            return total + n
        }
    }

    nonisolated static func fetchManifest() async throws -> Manifest {
        let (data, resp) = try await URLSession.shared.data(from: releaseBase.appendingPathComponent("manifest.json"))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw ModelError.unavailable }
        return try JSONDecoder().decode(Manifest.self, from: data)
    }

    func loadManifest() async throws -> Manifest {
        if let manifest { return manifest }
        let m = try await Self.fetchManifest()
        manifest = m
        for name in Self.known where !isInstalled(name) { states[name] = m.models[name] == nil ? .unknown : .notInstalled }
        return m
    }

    /// Download size, if known.
    func size(_ name: String) -> Int? { manifest?.models[name]?.bytes }

    enum ModelError: Error, LocalizedError {
        case unavailable, checksum, unpack
        var errorDescription: String? {
            switch self {
            case .unavailable: "The model couldn't be downloaded. Check the internet connection and try again."
            case .checksum: "The download was damaged (checksum mismatch). Please try again."
            case .unpack: "The download couldn't be unpacked."
            }
        }
    }

    /// Downloads and installs a model if needed; returns its location.
    @discardableResult
    func ensure(_ name: String) async throws -> URL {
        if isInstalled(name) { states[name] = .installed; return url(name) }
        let m = try await loadManifest()
        guard let entry = m.models[name] else { throw ModelError.unavailable }
        states[name] = .downloading(0)
        do {
            try await Self.install(name, entry: entry, into: directory) { [weak self] f in
                Task { @MainActor in
                    guard let self else { return }
                    self.states[name] = f < 1 ? .downloading(f) : .installing
                }
            }
            states[name] = .installed
            return url(name)
        } catch {
            states[name] = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Downloads `entry`, checks its SHA-256 and unpacks it to `dir/<name>.mlmodelc`. Any thread.
    nonisolated static func install(_ name: String, entry: Entry, into dir: URL,
                                    progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = try await Downloader.fetch(releaseBase.appendingPathComponent(entry.file), progress: progress)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await Offload.run(.utility) { () throws -> Void in
            guard try sha256(tmp) == entry.sha256 else { throw ModelError.checksum }
            let staging = dir.appendingPathComponent(".staging-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: staging) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k", tmp.path, staging.path]
            try p.run(); p.waitUntilExit()
            let unpacked = staging.appendingPathComponent("\(name).mlmodelc")
            guard p.terminationStatus == 0, FileManager.default.fileExists(atPath: unpacked.path) else { throw ModelError.unpack }
            let dest = dir.appendingPathComponent("\(name).mlmodelc")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: unpacked, to: dest)
        }
    }

    func remove(_ name: String) {
        try? FileManager.default.removeItem(at: url(name))
        states[name] = manifest?.models[name] == nil ? .unknown : .notInstalled
    }

    nonisolated static func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Which object-removal model to use on this Mac: LaMa (best) on Apple silicon,
    /// MI-GAN (fast, small) on Intel, unless the user chose otherwise.
    func removalModel(preferBest: Bool) -> String {
        preferBest ? "LaMaInpaint" : "MIGANInpaint"
    }
}

/// URLSession download with progress, as async/await.
final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var cont: CheckedContinuation<URL, Error>?
    private let progress: @Sendable (Double) -> Void
    private var lastReport = 0.0

    private init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }

    static func fetch(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let d = Downloader(progress: progress)
        let session = URLSession(configuration: .default, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                d.cont = c
                session.downloadTask(with: url).resume()
            }
        } onCancel: { session.invalidateAndCancel() }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten w: Int64, totalBytesExpectedToWrite t: Int64) {
        guard t > 0 else { return }
        let f = Double(w) / Double(t)
        if f - lastReport >= 0.01 || f >= 1 { lastReport = f; progress(f) }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { cont?.resume(throwing: ModelStore.ModelError.unavailable); cont = nil; return }
        // The file is deleted when this returns: keep a copy.
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent("pf-model-\(UUID().uuidString).zip")
        do { try FileManager.default.moveItem(at: location, to: keep); cont?.resume(returning: keep) }
        catch { cont?.resume(throwing: error) }
        cont = nil
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { cont?.resume(throwing: error); cont = nil }
    }
}
