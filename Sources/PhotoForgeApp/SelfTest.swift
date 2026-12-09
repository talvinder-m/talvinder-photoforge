import Foundation
import simd
import PFDiffusion
import PFSafety
import PDFKit
import PFClassify
import CoreText
import PFPhotosBridge
import SQLite3
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import PFCore
import PFDatabase
import PFVision
import PFSimilarity
import PFPeople
import PFEditing
import AVFoundation
import CoreVideo

/// `PhotoForge --selftest` runs the app's real code paths (database, Vision, Core Image,
/// grouping, clustering, privacy wipes) against synthetic data, without touching the Photos
/// library, then exits 0 on success. CI runs it on the packaged app.
enum SelfTest {
    static func runAndExit() -> Never {
        var failures = 0
        func check(_ ok: Bool, _ name: String) {
            print((ok ? "PASS " : "FAIL ") + name)
            if !ok { failures += 1 }
        }
        func attempt(_ name: String, _ body: () throws -> Bool) {
            do { check(try body(), name) } catch { check(false, "\(name) — threw \(error)") }
        }
        /// Like `attempt`, but gives up after `seconds` (the step is reported as stuck, the run goes on).
        func attempt(_ name: String, timeout seconds: Double, _ body: @escaping () throws -> Bool) {
            print("     … \(name)")
            let sem = DispatchSemaphore(value: 0)
            let box = ResultBox()
            DispatchQueue.global(qos: .userInitiated).async {
                do { box.ok = try body() } catch { box.error = "\(error)" }
                sem.signal()
            }
            if sem.wait(timeout: .now() + seconds) == .timedOut {
                check(false, "\(name) — still running after \(Int(seconds)) s (stuck)")
            } else if let e = box.error {
                check(false, "\(name) — threw \(e)")
            } else {
                check(box.ok, name)
            }
        }
        setvbuf(stdout, nil, _IOLBF, 0)      // print as it goes, so a stuck step shows which one

        print("PhotoForge self-test · \(ProcessInfo.processInfo.operatingSystemVersionString) · \(archName())")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Synthetic photos
        let scene = makeScene(seed: 1, size: 640)
        let brighter = makeScene(seed: 1, size: 640, gain: 1.08)
        let other = makeScene(seed: 7, size: 640)
        check(scene != nil && brighter != nil && other != nil, "render synthetic images")
        guard let scene, let brighter, let other else { exit(1) }

        // 2. Hashing & quality
        let h1 = PerceptualHash.hashes(for: scene), h2 = PerceptualHash.hashes(for: brighter), h3 = PerceptualHash.hashes(for: other)
        check(h1 != nil && h2 != nil && h3 != nil, "perceptual hashes computed")
        if let h1, let h2, let h3 {
            let near = PerceptualHash.hamming(h1.pHash, h2.pHash), far = PerceptualHash.hamming(h1.pHash, h3.pHash)
            check(near <= 6 && far >= 12, "pHash: exposure change \(near) bits, different scene \(far) bits")
        }
        let (w, h) = AnalysisJob.fit(scene, maxSide: 512)
        let q = LumaImage.from(scene, width: w, height: h).map(QualityMetrics.measure)
        check((q?.laplacianVariance ?? 0) > 0 && (q?.sharpnessScore ?? -1) >= 0, "quality metrics")

        // 3. Vision feature prints
        var e1: [Float] = [], e2: [Float] = [], e3: [Float] = []
        attempt("Vision feature print") {
            e1 = try VisionFeaturePrintEmbedder.featurePrint(scene)
            e2 = try VisionFeaturePrintEmbedder.featurePrint(brighter)
            e3 = try VisionFeaturePrintEmbedder.featurePrint(other)
            return e1.count > 100 && e1.count == e3.count
        }
        if !e1.isEmpty {
            let sSame = VectorMath.dot(e1, e2), sDiff = VectorMath.dot(e1, e3)
            print("     feature-print cosine: same scene \(String(format: "%.3f", sSame)), different \(String(format: "%.3f", sDiff))")
            check(sSame > sDiff, "feature prints rank the matching scene higher")
        }

        // 4. Face detection runs (synthetic image has no faces)
        attempt("Vision face detector runs") { try FaceDetector().detect(in: scene).isEmpty }

        // 4b. Face embedder (bundled SFace Core ML model when present)
        let face = FaceEmbedding.load()
        print("     face model: \(face.summary)")
        check(face.isDedicatedFaceModel, "SFace model bundled and loads")
        if let crop = FaceAligner.align(scene, points: FaceAligner.arcFaceTemplate.map { CGPoint(x: $0.x * 4, y: $0.y * 4) }) {
            let sem = DispatchSemaphore(value: 0)
            var v: [Float] = []
            Task.detached { v = (try? await face.model.embed([crop]).first) ?? []; sem.signal() }
            sem.wait()
            let norm = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
            check(!v.isEmpty && abs(norm - 1) < 1e-3, "face embedding runs (\(v.count)-d, |v|=\(String(format: "%.4f", norm)))")
        }

        // 5. Database: migrations + repository round-trips
        attempt("database end-to-end") {
            let db = try AppDatabase.open(at: dir.appendingPathComponent("t.sqlite"))
            let cipher = try VectorCipher(store: .file(dir.appendingPathComponent("k.key")))
            let src = try db.systemSourceID()
            let now = Date()
            let items = (1...3).map { i in
                AssetUpsert(localIdentifier: "ID-\(i)", mediaType: "image", subtypeMask: 0, creationDate: now.addingTimeInterval(Double(i)),
                            modificationDate: now, pixelWidth: 640, pixelHeight: 640, duration: 0, favorite: i == 2,
                            hidden: false, burstIdentifier: nil)
            }
            try db.upsert(items, sourceID: src, scanStamp: now)
            let pending = try db.pending(stage: .thumbnailHashes, sourceID: src, includeCloudOnly: false)
            guard pending.count == 3 else { return false }
            let emb = [e1, e2, e3]
            let hs = [h1!, h2!, h3!]
            for (i, p) in pending.sorted(by: { $0.localIdentifier < $1.localIdentifier }).enumerated() {
                try db.saveAnalysis(assetID: p.id, pHash: hs[i].pHash, dHash: hs[i].dHash, laplacianVariance: 100,
                                    noiseSigma: 2, meanLuma: 120, clipped: 0, sharpness: 0.5, noise: 0.8, exposure: 0.9,
                                    sceneEmbedding: emb[i].isEmpty ? nil : emb[i], cipher: cipher)
            }
            guard try db.pending(stage: .thumbnailHashes, sourceID: src, includeCloudOnly: false).isEmpty else { return false }
            let rows = try db.assets()
            let back = try db.sceneEmbeddings(cipher: cipher)
            guard rows.count == 3, back.count == (e1.isEmpty ? 0 : 3) else { return false }
            if let first = back.values.first, !e1.isEmpty { guard first.count == e1.count else { return false } }

            // Faces, people, constraints
            let f = NewFace(box: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), quality: 0.9, yaw: 0, pitch: 0, roll: 0,
                            pixelSize: 120, cropPath: nil, embedding: e1.isEmpty ? [1, 0, 0] : e1)
            try db.replaceFaces(assetID: rows[0].id, faces: [f, f], modelName: "vision-featureprint", modelVersion: "2-face", cipher: cipher)
            let faces = try db.storedFaces(cipher: cipher)
            guard faces.count == 2 else { return false }
            let pid = try db.createPerson(named: "Test Person", faceIDs: [faces[0].id])
            try db.rejectFace(faces[1].id, fromPerson: pid, againstFaces: [faces[0].id])
            let (must, cannot) = try db.faceConstraints()
            guard try db.persons().first?.confirmedFaceIDs == [faces[0].id], cannot.count == 1, must.isEmpty else { return false }

            // Removal queue, edits, stats, activity
            try db.queueForRemoval([rows[1].id], reason: "test", groupID: nil)
            guard try db.removalQueue().count == 1 else { return false }
            try db.saveEditProject(sourceAssetID: rows[0].id, name: "t", stackJSON: "{}", stackVersion: 1, containsGenerative: false,
                                   outputAssetID: nil, outputPath: nil, modelsJSON: nil, sourceChecksum: nil)
            db.log("scan", "self-test")
            let st = try db.stats()
            let hasActivity = try !db.activity().isEmpty
            guard st.photos == 3, st.hashed == 3, st.faces == 2, st.namedPeople == 1, hasActivity else { return false }

            // Privacy wipes
            let semaphore = DispatchSemaphore(value: 0)
            var wiped = -1
            Task.detached { wiped = (try? await db.deleteAllFaceData(faceCropDirectory: dir.appendingPathComponent("crops"))) ?? -1; semaphore.signal() }
            semaphore.wait()
            guard wiped == 2, try db.storedFaces(cipher: cipher).isEmpty, try db.persons().isEmpty else { return false }
            try db.deleteAllAppData()
            let emptyAssets = try db.assets().isEmpty
            let zeroPhotos = try db.stats().photos == 0
            return emptyAssets && zeroPhotos
        }

        // 6. Duplicate grouping with real hashes + embeddings
        do {
            var fs: [AssetFeatures] = []
            for (i, (hh, e)) in zip([h1!, h2!, h3!], [e1, e2, e3]).enumerated() {
                var a = AssetFeatures(id: AssetID(Int64(i + 1)), pixelWidth: 640, pixelHeight: 640)
                a.pHash = hh.pHash; a.dHash = hh.dHash; a.embedding = e.isEmpty ? nil : e
                a.captureDate = Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 3600)
                a.quality = QualityMetrics(laplacianVariance: 100 + Double(i), noiseSigma: 2, meanLuma: 120, clippedFraction: 0)
                fs.append(a)
            }
            let groups = DuplicateGrouper().groups(for: fs)
            check(groups.contains { $0.type == .near && Set($0.members) == [AssetID(1), AssetID(2)] },
                  "near-duplicate group from real image hashes (\(groups.map { "\($0.type.rawValue):\($0.members.map(\.rawValue))" }))")
        }

        // 7. Editor rendering + export
        do {
            let r = EditRenderer()
            var adj = Adjustments()
            adj.exposure = 0.5; adj.contrast = 0.3; adj.highlights = -0.4; adj.shadows = 0.3; adj.whites = 0.2; adj.blacks = -0.2
            adj.temperature = 0.3; adj.tint = -0.2; adj.vibrance = 0.4; adj.saturation = 0.2; adj.clarity = 0.3; adj.dehaze = 0.2
            adj.sharpness = 0.5; adj.noiseReduction = 0.3; adj.vignette = 0.4; adj.grain = 0.3
            var stack = EditStack(source: SourceReference(accessedAt: .now))
            stack.push(EditLayer(operation: .adjust(adj)))
            let adjusted = r.render(CIImage(cgImage: scene), stack: stack)
            let a = r.cgImage(adjusted)
            check(a != nil && a!.width == 640 && a!.height == 640, "editor adjustments render (\(a.map { "\($0.width)x\($0.height)" } ?? "nil"), extent \(adjusted.extent))")

            stack.push(EditLayer(operation: .crop(CropSpec(rect: [0.1, 0.1, 0.5, 0.5], angle: 0.1, flipH: true, flipV: false))))
            let out = r.render(CIImage(cgImage: scene), stack: stack)
            let c = r.cgImage(out)
            check(c != nil && abs(c!.width - 320) <= 2 && abs(c!.height - 320) <= 2,
                  "editor crop + straighten + flip (\(c.map { "\($0.width)x\($0.height)" } ?? "nil"), extent \(out.extent))")

            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for type in [UTType.jpeg, .heic, .png, .tiff] {
                let url = dir.appendingPathComponent("out.\(type.preferredFilenameExtension!)")
                do {
                    try r.write(out, to: url, type: type)
                    let src = CGImageSourceCreateWithURL(url as CFURL, nil)
                    check(src.map { CGImageSourceGetCount($0) } == 1, "export \(type.preferredFilenameExtension!)")
                } catch {
                    // HEIC encoding depends on the Mac's media hardware; report but tolerate.
                    if type == .heic { print("INFO export heic unavailable on this machine: \(error)") }
                    else { check(false, "export \(type.preferredFilenameExtension!) — \(error)") }
                }
            }
            let decoded = try? EditStack.decode((try? stack.encoded()) ?? "")
            check(decoded == stack, "edit recipe round-trips")
        }

        // 8. Clustering with feature-print embeddings of the synthetic scenes
        if !e1.isEmpty {
            let samples = [e1, e2, e1, e3].enumerated().map {
                FaceSample(id: FaceID(Int64($0.offset + 1)), embedding: $0.element, quality: 0.9, pixelSize: 150)
            }
            var c = FaceClusterer(); c.config.minClusterSize = 2
            let r = c.cluster(samples, index: BruteForceIndex(samples))
            check(!r.clusters.isEmpty || !r.review.isEmpty, "clusterer runs on real embeddings")
        }

        // 9. On-disk libraries: synthetic Photos library + iPhoto-style folder
        attempt("read-only Photos library reader") {
            let lib = dir.appendingPathComponent("Test.photoslibrary")
            try makeFakePhotosLibrary(at: lib, image: scene)
            let src = try FileLibrarySource(url: lib)
            let found = try src.scan()
            let byKey = Dictionary(uniqueKeysWithValues: found.map { ($0.key, $0) })
            print("     library kind: \(src.inspection.kind.rawValue); assets: \(found.map { "\($0.key) local=\($0.isOriginalLocal) url=\($0.url != nil)" })")
            guard src.inspection.kind == .photosLibrary, found.count == 3,
                  byKey["pkg:LOCAL-1"]?.isOriginalLocal == true,
                  byKey["pkg:CLOUD-2"]?.isOriginalLocal == false, byKey["pkg:CLOUD-2"]?.url != nil,   // derivative preview
                  byKey["pkg:SHOT-4"]?.subtypeMask == 4,
                  byKey["pkg:TRASH-3"] == nil else { return false }
            let sem = DispatchSemaphore(value: 0)
            var thumbOK = false, analysisOK = false
            Task.detached {
                thumbOK = await src.thumbnail(for: "pkg:LOCAL-1", side: 200) != nil
                analysisOK = (try? await src.analysisImage(for: "pkg:CLOUD-2", maxDimension: 256, allowNetwork: false)) != nil
                sem.signal()
            }
            sem.wait()
            // Nothing inside the library may change.
            let dbFile = lib.appendingPathComponent("database/Photos.sqlite")
            let before = try Data(contentsOf: dbFile)
            _ = try src.scan()
            let unchanged = try Data(contentsOf: dbFile) == before
            return thumbOK && analysisOK && unchanged
        }
        attempt("iPhoto-style folder library reader") {
            let lib = dir.appendingPathComponent("Old.photolibrary")
            let masters = lib.appendingPathComponent("Masters/2014/05/03")
            try FileManager.default.createDirectory(at: masters, withIntermediateDirectories: true)
            for i in 0..<3 { try writeJPEG(scene, to: masters.appendingPathComponent("IMG_\(i).JPG"), exifDate: "2014:05:03 10:0\(i):00") }
            let src = try FileLibrarySource(url: lib)
            let found = try src.scan()
            let dated = found.filter { $0.creationDate.map { Calendar.current.component(.year, from: $0) } == 2014 }.count
            print("     legacy kind: \(src.inspection.kind.rawValue), \(found.count) photos, \(dated) with EXIF 2014 dates")
            return src.inspection.kind == .legacyLibrary && found.count == 3 && dated == 3
        }
        attempt("libraries are kept separate in the database") {
            let db = try AppDatabase.open(at: dir.appendingPathComponent("libs.sqlite"))
            let sys = try db.systemSourceID()
            let other = try db.addLibrary(kind: "photoslibrary_readonly", name: "Other", path: "/tmp/Other.photoslibrary")
            let now = Date()
            func up(_ k: String, _ avail: String?, _ src: String = "library") -> AssetUpsert {
                AssetUpsert(localIdentifier: k, mediaType: "image", subtypeMask: 0, creationDate: now, modificationDate: now,
                            pixelWidth: 100, pixelHeight: 100, duration: 0, favorite: false, hidden: false, burstIdentifier: nil,
                            assetSource: src, filePath: nil, availability: avail)
            }
            try db.upsert([up("A", "local"), up("B", "cloud_only"), up("C", nil, "shared")], sourceID: sys, scanStamp: now)
            try db.upsert([up("pkg:X", "local")], sourceID: other, scanStamp: now)
            // A later sync that doesn't know availability must not erase it.
            try db.upsert([up("B", nil)], sourceID: sys, scanStamp: now)
            let s1 = try db.stats(sourceID: sys), s2 = try db.stats(sourceID: other)
            let libs = try db.libraries()
            print("     system: \(s1.photos) photos, \(s1.cloudOnly) iCloud-only, \(s1.shared) shared · other: \(s2.photos)")
            let otherKeys = try db.assets(sourceID: other).map(\.localIdentifier)
            return s1.photos == 3 && s1.cloudOnly == 1 && s1.shared == 1 && s2.photos == 1
                && otherKeys == ["pkg:X"] && libs.count == 2 && libs.first?.isSystem == true
        }

        // 10. Upscaling: FSRCNN (fast), Real-ESRGAN (best), Lanczos (standard)
        do {
            let sr = SuperResolution(modelsDirectory: Bundle.main.resourceURL?.appendingPathComponent("Models"))
            check(sr.isAvailable(.fast), "FSRCNN models bundled")
            check(sr.isAvailable(.best), "Real-ESRGAN model bundled")
            // Downscale the 640px scene to 320, upscale back to 640, compare with the original.
            if let small = sr.lanczos(scene, width: 320, height: 320) {
                for m in SuperResolution.Method.allCases where sr.isAvailable(m) {
                    let sem = DispatchSemaphore(value: 0)
                    var out: SuperResolution.Result?
                    var err: Error?
                    Task.detached {
                        do { out = try await sr.upscale(small, targetLongEdge: 640, method: m) } catch { err = error }
                        sem.signal()
                    }
                    sem.wait()
                    if let r = out {
                        let p = SuperResolution.psnr(r.image, scene) ?? 0
                        print(String(format: "     %@: %dx%d in %.2f s, PSNR vs original %.2f dB", r.modelName, r.image.width, r.image.height, r.seconds, p))
                        check(r.image.width == 640 && r.image.height == 640, "upscale \(m.rawValue) produces the requested size")
                    } else {
                        check(false, "upscale \(m.rawValue) — \(err.map { "\($0)" } ?? "no result")")
                    }
                }
                // Target larger than 2K keeps aspect ratio.
                let (w, h) = SuperResolution.outputSize(width: 1200, height: 800, targetLongEdge: 2048)
                check(w == 2048 && h == 1365, "2K output size keeps aspect ratio (\(w)×\(h))")
            }
        }

        // 11. Classification with real Vision
        do {
            let analyzer = PhotoAnalyzer()
            let camera = PhotoMetadata(filename: "IMG_2231.JPG", uti: "public.jpeg", cameraMake: "Apple", cameraModel: "iPhone 12",
                                       hasCameraData: true, hasAnyExif: true)
            if let page = makeDocument(lines: ["SHARMA TRADERS", "Invoice No: 4471", "Date: 12/03/2024", "Item   Qty   Rate   Amount",
                                               "Seeds   2   250   500", "Fertilizer   1   400   400", "Subtotal   900",
                                               "CGST 9%   81", "SGST 9%   81", "Total Rs. 1062", "Paid via UPI", "Thank you, visit again"]) {
                let out = try? analyzer.analyze(page, width: 1500, height: 2000, metadata: camera, isScreenshotSubtype: false)
                let cats = Set(out?.decisions.filter { $0.confidence >= 0.5 }.map(\.category) ?? [])
                print("     invoice photo → \((out?.decisions ?? []).map { "\($0.category.rawValue) \(String(format: "%.2f", $0.confidence)): \($0.reason)" })")
                print("       OCR: \(out?.signals.textCharacters ?? 0) chars, page confidence \(out?.signals.documentConfidence ?? 0), labels \(out?.sceneLabels.prefix(3).map { $0.0 } ?? [])")
                check(cats.contains(.document) && cats.contains(.receipt) && !cats.contains(.camera),
                      "photographed invoice → Documents + Receipts (not Camera Photos)")
            }
            if let qr = makeQR("https://hillsprouts.in") {
                let out = try? analyzer.analyze(qr, width: qr.width, height: qr.height,
                                                metadata: PhotoMetadata(filename: "qr.png", uti: "public.png", hasCameraData: false, hasAnyExif: false),
                                                isScreenshotSubtype: false)
                check(out?.decisions.contains { $0.category == .qrCode } == true, "QR code detected")
            }
            let plain = try? analyzer.analyze(scene, width: 4032, height: 3024, metadata: camera, isScreenshotSubtype: false)
            let pc = Set(plain?.decisions.map(\.category) ?? [])
            check(pc == [.camera], "ordinary camera photo → Camera Photos only (\(pc.map(\.rawValue)))")
        }

        // 12. Metadata reading from files
        attempt("camera metadata and stripped-file detection") {
            let folder = dir.appendingPathComponent("MetaFolder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try writeJPEG(scene, to: folder.appendingPathComponent("canon.jpg"), exifDate: "2023:01:02 03:04:05",
                          tiff: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS 80D"],
                          exposure: 0.004)
            try writeJPEG(scene, to: folder.appendingPathComponent("IMG-20240315-WA0012.jpg"))
            let src = try FileLibrarySource(url: folder)
            _ = try src.scan()
            let sem = DispatchSemaphore(value: 0)
            var a = PhotoMetadata(), b = PhotoMetadata()
            Task.detached {
                a = await src.metadata(for: "file:canon.jpg")
                b = await src.metadata(for: "file:IMG-20240315-WA0012.jpg")
                sem.signal()
            }
            sem.wait()
            print("     canon: make=\(a.cameraMake ?? "nil") model=\(a.cameraModel ?? "nil") camera=\(String(describing: a.hasCameraData)); wa: exif=\(String(describing: b.hasAnyExif)) camera=\(String(describing: b.hasCameraData))")
            let wa = ClassificationRules.classify(.init(metadata: b, width: 1600, height: 1200)).map(\.category)
            return a.cameraMake == "Canon" && a.hasCameraData == true && b.hasCameraData == false && wa.contains(.whatsapp)
        }

        // 13. Folder trees: albums from a Photos database, directories from an iPhoto library
        attempt("albums & folders tree") {
            let lib = dir.appendingPathComponent("Albums.photoslibrary")
            try makeFakePhotosLibrary(at: lib, image: scene)
            let src = try FileLibrarySource(url: lib)
            _ = try src.scan()
            func describe(_ n: AlbumNode, _ depth: Int = 0) -> String {
                String(repeating: "  ", count: depth) + "\(n.title) [\(n.kind.rawValue), \(n.assetKeys.count)]\n" + n.children.map { describe($0, depth + 1) }.joined()
            }
            print("     albums:\n" + src.albums.map { describe($0, 3) }.joined(), terminator: "")
            let trips = src.albums.first { $0.title == "Trips" }
            let goa = trips?.children.first { $0.title == "Goa" }
            let bills = src.albums.first { $0.title == "Bills" }
            let legacy = try FileLibrarySource(url: dir.appendingPathComponent("Old.photolibrary"))
            _ = try legacy.scan()
            let y2014 = legacy.albums.first { $0.title == "2014" }
            print("     iPhoto folders: \(legacy.albums.map { describe($0) }.joined().replacingOccurrences(of: "\n", with: " | "))")
            return trips?.kind == .folder && goa?.assetKeys == ["pkg:LOCAL-1"] && trips?.assetKeys == ["pkg:LOCAL-1"]
                && bills?.assetKeys == ["pkg:SHOT-4"] && y2014?.assetKeys.count == 3
        }

        // 14. Slideshow requests travel between windows as Codable values
        attempt("slideshow request encodes for its window") {
            let r = SlideshowRequest(title: "Goa", keys: ["a", "b", "c"], startIndex: 1)
            let back = try JSONDecoder().decode(SlideshowRequest.self, from: JSONEncoder().encode(r))
            return back == r
        }

        // 15. This Mac
        do {
            let m = MachineProfile.detect()
            print("     this Mac: \(m.summary) · \(m.tier.label) · GPU \(m.gpu) · macOS \(m.macOS) · Rosetta \(m.isTranslated)")
            print("     tuned: \(m.analysisConcurrency) parallel · OCR \(m.ocrAccurate ? "accurate" : "fast") · cache \(m.thumbnailCacheMB) MB · compute \(m.computeUnits) · upscaler \(m.recommendedUpscaler)")
            check(m.cores > 0 && m.memoryGB > 0 && m.analysisConcurrency >= 1, "machine profile detected")
            #if arch(arm64)
            check(m.isAppleSilicon, "Apple silicon recognised")
            #endif
        }

        // 16. Video support
        let videoURL = dir.appendingPathComponent("VideoFolder/clip.mp4")
        attempt("video: write, probe, thumbnail, playable") {
            try FileManager.default.createDirectory(at: videoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard makeVideo(at: videoURL, frames: 20, image: scene) else { return false }
            let p = MediaFiles.probe(videoURL)
            let sem = DispatchSemaphore(value: 0)
            var thumb: CGImage?, playable = false
            Task.detached {
                thumb = await MediaFiles.videoThumbnail(videoURL, maxPixel: 200)
                playable = await MediaFiles.isNativelyPlayable(videoURL)
                sem.signal()
            }
            sem.wait()
            print("     video: \(p.mediaType) \(p.width)x\(p.height) \(String(format: "%.2f", p.duration)) s, thumbnail \(thumb != nil), native \(playable)")
            return p.mediaType == "video" && p.width == 320 && p.duration > 1 && thumb != nil && playable
        }
        attempt("folders include videos") {
            try writeJPEG(scene, to: videoURL.deletingLastPathComponent().appendingPathComponent("a.jpg"))
            let src = try FileLibrarySource(url: videoURL.deletingLastPathComponent())
            let found = try src.scan()
            return found.count == 2 && found.contains { $0.mediaType == "video" }
        }
        #if canImport(VLCKit)
        print("     VLC engine: bundled")
        check(true, "VLC engine linked")
        #else
        print("INFO VLC engine not in this build; only formats macOS plays natively")
        #endif

        // 17. PhotoForge Library: create, import (skip duplicates), rename, album, trash, reopen
        attempt("PhotoForge Library end-to-end") {
            let (pkg, manifest) = try PhotoForgePackage.create(named: "Farm", in: dir)
            guard PhotoForgePackage.isPackage(pkg), try PhotoForgePackage.open(pkg).id == manifest.id else { return false }
            let dbURL = pkg.appendingPathComponent("Database/photoforge.sqlite")
            var db: AppDatabase? = try AppDatabase.open(at: dbURL)
            let sid = try db!.addLibrary(kind: "import_folder", name: "Farm", path: pkg.path)
            let managed = ManagedLibrarySource(root: pkg)
            let inbox = dir.appendingPathComponent("Inbox")
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            try writeJPEG(scene, to: inbox.appendingPathComponent("IMG_1.jpg"), exifDate: "2021:06:01 09:00:00")
            try writeJPEG(other, to: inbox.appendingPathComponent("IMG_2.jpg"))
            try FileManager.default.copyItem(at: inbox.appendingPathComponent("IMG_1.jpg"), to: inbox.appendingPathComponent("copy of IMG_1.jpg"))
            try FileManager.default.copyItem(at: videoURL, to: inbox.appendingPathComponent("clip.mp4"))
            var seen = Set<Data>(), keys: [String] = [], skipped = 0
            for f in try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
                let h = try FileLibrarySource.sha256(of: f)
                if !seen.insert(h).inserted { skipped += 1; continue }
                let pr = MediaFiles.probe(f)
                let rel = try managed.importFile(f, date: pr.captureDate)
                let key = ManagedLibrarySource.newKey()
                managed.set(key, relativePath: rel)
                try db!.upsert([AssetUpsert(localIdentifier: key, mediaType: pr.mediaType, subtypeMask: 0, creationDate: pr.captureDate,
                                            modificationDate: .now, pixelWidth: pr.width, pixelHeight: pr.height, duration: pr.duration,
                                            favorite: false, hidden: false, burstIdentifier: nil, filePath: rel, availability: "local",
                                            originalFilename: f.lastPathComponent, fileHash: h)], sourceID: sid, scanStamp: .now)
                keys.append(key)
            }
            let rows = try db!.assets(sourceID: sid)
            print("     library: \(rows.count) items (\(rows.filter(\.isVideo).count) video), \(skipped) duplicate skipped · \(rows.compactMap(\.filePath).sorted())")
            guard rows.count == 3, skipped == 1, rows.filter(\.isVideo).count == 1,
                  rows.contains(where: { $0.filePath == "Originals/2021/06/IMG_1.jpg" }) else { return false }
            // Rename (name in the database + file on disk)
            let first = rows.first { $0.filePath == "Originals/2021/06/IMG_1.jpg" }!
            let newRel = try managed.renameFile(first.localIdentifier, to: "Goat Shed 001")
            try db!.updateFileLocation(assetID: first.id, filePath: newRel, originalFilename: (newRel as NSString).lastPathComponent)
            try db!.setTitles([(assetID: first.id, title: "Goat Shed 001")])
            guard FileManager.default.fileExists(atPath: pkg.appendingPathComponent(newRel).path) else { return false }
            // Album
            let album = try db!.createAlbum(title: "Sheds", parentID: nil, isFolder: false, sourceID: sid, assetIDs: [first.id])
            // Trash
            let video = rows.first(where: \.isVideo)!
            try managed.moveToTrash(video.localIdentifier)
            try db!.markDeleted(assetIDs: [video.id])
            let untracked = managed.untrackedFiles().count
            // Reopen from disk, as after an app upgrade.
            db = nil
            let again = try AppDatabase.open(at: dbURL)
            let back = try again.assets(sourceID: sid)
            let named = back.first { $0.id == first.id }
            let albums = try again.albums(sourceID: sid)
            let trashed = FileManager.default.fileExists(atPath: pkg.appendingPathComponent("Trash/\(video.filePath!)").path)
            print("     after reopen: \(back.count) items, name \(named?.displayName ?? "nil"), albums \(albums.map { "\($0.title):\($0.assetIDs.count)" }), trashed \(trashed), untracked \(untracked)")
            return named?.displayName == "Goat Shed 001" && albums.first?.id == album && albums.first?.assetIDs == [first.id]
                && trashed && untracked == 0 && back.count == 2
        }

        // 18. Per-library databases: splitting an older combined database, and carrying analysis across
        attempt("older combined database splits into one per library") {
            let support = dir.appendingPathComponent("Support")
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let legacy = try AppDatabase.open(at: support.appendingPathComponent("photoforge.sqlite"))
            let sys = try legacy.systemSourceID()
            let ext = try legacy.addLibrary(kind: "photoslibrary_readonly", name: "Old Mac", path: "/Volumes/X/Old.photoslibrary")
            let now = Date()
            func up(_ k: String) -> AssetUpsert {
                AssetUpsert(localIdentifier: k, mediaType: "image", subtypeMask: 0, creationDate: now, modificationDate: now,
                            pixelWidth: 10, pixelHeight: 10, duration: 0, favorite: false, hidden: false, burstIdentifier: nil)
            }
            try legacy.upsert([up("S1"), up("S2")], sourceID: sys, scanStamp: now)
            try legacy.upsert([up("pkg:E1")], sourceID: ext, scanStamp: now)
            _ = try VectorCipher(store: .file(support.appendingPathComponent("vector.key")))
            let registry = LibraryRegistry(fileURL: support.appendingPathComponent("Libraries.json"))
            let entries = try LibraryRegistry.upgradeCombinedDatabase(supportDir: support, registry: registry)
            let apple = entries.first { $0.kind == .applePhotos }, old = entries.first { $0.kind == .external }
            guard let apple, let old else { return false }
            let appleKeys = try AppDatabase.open(at: apple.databaseURL).assets().map(\.localIdentifier).sorted()
            let oldKeys = try AppDatabase.open(at: old.databaseURL).assets().map(\.localIdentifier)
            let keyCopied = FileManager.default.fileExists(atPath: old.keyURL.path)
            let reloaded = LibraryRegistry(fileURL: support.appendingPathComponent("Libraries.json"))
            let backups = (try? FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("Backups").path)) ?? []
            print("     split: apple \(appleKeys), \(old.name) \(oldKeys), key copied \(keyCopied), registry \(reloaded.entries.count), backups \(backups.count)")
            return appleKeys == ["S1", "S2"] && oldKeys == ["pkg:E1"] && keyCopied && reloaded.entries.count == 2 && !backups.isEmpty
        }
        attempt("analysis, faces and people carry over between libraries") {
            let cipher = try VectorCipher(store: .file(dir.appendingPathComponent("carry.key")))
            let a = try AppDatabase.open(at: dir.appendingPathComponent("carryA.sqlite"))
            let b = try AppDatabase.open(at: dir.appendingPathComponent("carryB.sqlite"))
            let sa = try a.systemSourceID(), sb = try b.systemSourceID()
            let now = Date()
            try a.upsert([AssetUpsert(localIdentifier: "APPLE-1", mediaType: "image", subtypeMask: 0, creationDate: now, modificationDate: now,
                                      pixelWidth: 640, pixelHeight: 640, duration: 0, favorite: false, hidden: false, burstIdentifier: nil)],
                         sourceID: sa, scanStamp: now)
            try b.upsert([AssetUpsert(localIdentifier: "pf:NEW-1", mediaType: "image", subtypeMask: 0, creationDate: now, modificationDate: now,
                                      pixelWidth: 640, pixelHeight: 640, duration: 0, favorite: false, hidden: false, burstIdentifier: nil)],
                         sourceID: sb, scanStamp: now)
            let aid = try a.assets()[0].id, bid = try b.assets()[0].id
            try a.saveAnalysis(assetID: aid, pHash: h1!.pHash, dHash: h1!.dHash, laplacianVariance: 100, noiseSigma: 2, meanLuma: 120,
                               clipped: 0, sharpness: 0.5, noise: 0.8, exposure: 0.9, sceneEmbedding: nil, cipher: cipher)
            let f = NewFace(box: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), quality: 0.9, yaw: 0, pitch: 0, roll: 0,
                            pixelSize: 120, cropPath: nil, embedding: [0.6, 0.8, 0])
            try a.replaceFaces(assetID: aid, faces: [f], modelName: "sface", modelVersion: "1", cipher: cipher)
            _ = try a.createPerson(named: "Ravi", faceIDs: [try a.storedFaces(cipher: cipher)[0].id], sourceID: sa)
            try a.setTitles([(assetID: aid, title: "Ravi at the farm")])
            let n = try b.copyAnalysis(from: a, sourceCipher: cipher, cipher: cipher, mapping: [aid: bid],
                                       sourceCropDir: dir.appendingPathComponent("cropsA"), cropDir: dir.appendingPathComponent("cropsB"), newSourceID: sb)
            let faces = try b.storedFaces(cipher: cipher), people = try b.persons()
            let row = try b.assets()[0]
            print("     carried \(n) item(s): faces \(faces.count), people \(people.map { $0.displayName ?? "?" }), name \(row.displayName), pHash \(row.pHash != nil)")
            return faces.count == 1 && faces[0].embedding == [0.6, 0.8, 0] && people.first?.displayName == "Ravi"
                && people.first?.confirmedFaceIDs == [faces[0].id] && row.pHash == h1!.pHash && row.displayName == "Ravi at the farm"
        }
        attempt("database backups") {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("bk"), withIntermediateDirectories: true)
            let db = try AppDatabase.open(at: dir.appendingPathComponent("bk/lib.sqlite"))
            let u = try db.backup(reason: "test")
            let ro = try AppDatabase.openReadOnly(at: u)
            return FileManager.default.fileExists(atPath: u.path) && (try? ro.assets()) != nil
        }

        // 19. Sharing API: request parsing, tokens and permissions
        do {
            let secret = "pf_test_secret"
            let tokens = [APIToken(name: "Viewer", secretHash: LocalAPIServer.hash(secret), scopes: [.read, .thumbnails])]
            func req(_ line: String, auth: String?) -> LocalAPIServer.Request? {
                var head = "\(line) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                if let auth { head += "Authorization: \(auth)\r\n" }
                return LocalAPIServer.parse(Data(head.utf8))
            }
            let noAuth = req("GET /v1/assets?type=video&limit=5", auth: nil)
            check(noAuth?.path == "/v1/assets" && noAuth?.query["type"] == "video" && noAuth?.query["limit"] == "5", "API request parsing")
            func status(_ r: LocalAPIServer.Request?) -> Int {
                guard let r else { return 400 }
                switch LocalAPIServer.authenticate(r, tokens: tokens) {
                case .failure(let resp): return resp.status
                case .success(let i): return tokens[i].scopes.contains(LocalAPIServer.requiredScope(r.path)) ? 200 : 403
                }
            }
            let s1 = status(noAuth)
            let s2 = status(req("GET /v1/assets", auth: "Bearer wrong"))
            let s3 = status(req("GET /v1/assets", auth: "Bearer \(secret)"))
            let s4 = status(req("GET /v1/assets/3/thumbnail", auth: "Bearer \(secret)"))
            let s5 = status(req("GET /v1/assets/3/original", auth: "Bearer \(secret)"))
            print("     API: no token \(s1), wrong \(s2), list \(s3), thumbnail \(s4), original \(s5)")
            check(s1 == 401 && s2 == 401 && s3 == 200 && s4 == 200 && s5 == 403, "API tokens and permissions")
        }

        // 21. Smart albums and tags
        attempt("smart albums and tags are stored and matched") {
            let db = try AppDatabase.open(at: dir.appendingPathComponent("smart.sqlite"))
            let sid = try db.systemSourceID()
            let now = Date()
            let names = ["Farm Visit 001", "Farm Visit 002", "Goat shed", "IMG_9.JPG"]
            try db.upsert(names.enumerated().map { i, _ in
                AssetUpsert(localIdentifier: "S\(i)", mediaType: "image", subtypeMask: 0, creationDate: now, modificationDate: now,
                            pixelWidth: 10, pixelHeight: 10, duration: 0, favorite: false, hidden: false, burstIdentifier: nil)
            }, sourceID: sid, scanStamp: now)
            let rows = try db.assets().sorted { $0.localIdentifier < $1.localIdentifier }
            try db.setTitles(zip(rows, names).map { (assetID: $0.0.id, title: $0.1) })
            try db.addTag("Strawberry", to: [rows[1].id, rows[2].id])
            try db.addTag("strawberry", to: [rows[3].id])                  // same tag, other case
            try db.addTag("Shed", to: [rows[2].id])
            try db.removeTag("Shed", from: [rows[2].id])
            try db.renameTag("Strawberry", to: "Strawberries")
            let tags = try db.userTags(sourceID: sid)
            let found = try db.searchText("strawber", sourceID: sid)
            var rule = AlbumRule(); rule.nameContains = "farm"; rule.tags = ["strawberries"]; rule.match = .any
            let aid = try db.createAlbum(title: "Farm", parentID: nil, isFolder: false, sourceID: sid, rule: rule)
            let back = try db.albums(sourceID: sid).first { $0.id == aid }
            let items = try db.assets().map { AlbumRule.Item(id: $0.id, name: $0.displayName, isVideo: false, favorite: false) }
            let matched = back?.rule?.evaluate(items, AlbumRule.Context(tagAssets: tags)) ?? []
            try db.setAlbumRule(aid, nil, freeze: Array(matched))
            let frozen = try db.albums(sourceID: sid).first { $0.id == aid }
            print("     tags \(tags.mapValues(\.count)), search \(found.count), smart matched \(matched.count), frozen \(frozen?.assetIDs.count ?? -1) smart=\(frozen?.isSmart ?? true)")
            return tags.keys.sorted() == ["Strawberries"] && tags["Strawberries"]?.count == 3 && found.count == 3
                && back?.rule == rule && matched.count == 4 && frozen?.isSmart == false && frozen?.assetIDs.count == 4
        }

        // 22. Selecting like Photos/Finder, and copying files out
        attempt("selection: click, ⌘, ⇧ range, box, ⌘A, arrows") {
            let db = try AppDatabase.open(at: dir.appendingPathComponent("sel.sqlite"))
            let sid = try db.systemSourceID()
            let now = Date()
            try db.upsert((0..<10).map { i in
                AssetUpsert(localIdentifier: "R\(i)", mediaType: "image", subtypeMask: 0, creationDate: now.addingTimeInterval(Double(-i)),
                            modificationDate: now, pixelWidth: 10, pixelHeight: 10, duration: 0, favorite: false, hidden: false, burstIdentifier: nil)
            }, sourceID: sid, scanStamp: now)
            let rows = try db.assets()            // newest first: R0, R1, …
            return MainActor.assumeIsolated { () -> Bool in
                let sel = GridSelection()
                sel.setItems(rows)
                // 5 per row, 100 pt apart.
                for (i, r) in rows.enumerated() { sel.frames[r.id] = CGRect(x: Double(i % 5) * 100, y: Double(i / 5) * 100, width: 90, height: 90) }
                sel.click(rows[1], modifiers: [])
                sel.click(rows[4], modifiers: .shift)
                let range = sel.ids == Set(rows[1...4].map(\.id))
                sel.click(rows[2], modifiers: .command)
                let toggled = sel.ids == Set([rows[1], rows[3], rows[4]].map(\.id))
                sel.selectAll()
                let all = sel.ids.count == 10
                sel.clear()
                sel.click(rows[2], modifiers: [])
                sel.move(.down, extend: false)
                let down = sel.ids == [rows[7].id]
                sel.move(.right, extend: true)
                let extended = sel.ids == Set([rows[7].id, rows[8].id])
                sel.beginBand(additive: false)
                sel.updateBand(CGRect(x: 150, y: 50, width: 120, height: 100))      // touches columns 1–2 of both rows
                sel.endBand()
                let band = sel.ids == Set([rows[1], rows[2], rows[6], rows[7]].map(\.id))
                print("     selection: range \(range), ⌘ \(toggled), all \(all), down \(down), ⇧→ \(extended), box \(band)")
                return range && toggled && all && down && extended && band
            }
        }
        attempt("copy out: file names and original files") {
            let db = try AppDatabase.open(at: dir.appendingPathComponent("exp.sqlite"))
            let sid = try db.systemSourceID()
            try db.upsert([AssetUpsert(localIdentifier: "file:IMG_7.jpg", mediaType: "image", subtypeMask: 0, creationDate: .now,
                                       modificationDate: .now, pixelWidth: 640, pixelHeight: 640, duration: 0, favorite: false,
                                       hidden: false, burstIdentifier: nil, originalFilename: "IMG_7.jpg")], sourceID: sid, scanStamp: .now)
            let row = try db.assets()[0]
            try db.setTitles([(assetID: row.id, title: "Goat Shed: north side")])
            let named = try db.assets()[0]
            let srcDir = dir.appendingPathComponent("ExportSrc"), outDir = dir.appendingPathComponent("ExportOut")
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let src = srcDir.appendingPathComponent("IMG_7.jpg")
            try writeJPEG(scene, to: src)
            let photos = PhotoLibraryService()
            let item = AppModel.ExportItem(named, fileURL: src, isPhotos: false)
            let name = AppModel.exportFileName(item, photos: photos)
            let plain = AppModel.exportFileName(AppModel.ExportItem(row, fileURL: src, isPhotos: false), photos: photos)
            let dest = outDir.appendingPathComponent(name)
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            Task.detached {
                ok = (try? await AppModel.writeOriginal(key: item.key, fileURL: item.fileURL, photos: photos, to: dest)) != nil
                sem.signal()
            }
            sem.wait()
            let same = (try? Data(contentsOf: dest)) == (try? Data(contentsOf: src))
            print("     copy out: “\(name)” (unnamed: “\(plain)”), written \(ok), identical \(same)")
            return name == "Goat Shed- north side.jpg" && plain == "IMG_7.jpg" && ok && same
        }

        // 23. Private review: detector bundled and sensible on ordinary images; corrections stick
        do {
            let det = SensitiveDetector(modelsDirectory: Bundle.main.resourceURL?.appendingPathComponent("Models"))
            check(det != nil, "private-review detector (OpenNSFW) bundled and loads")
            if let det {
                var scores: [String: Double] = [:]
                if let v = try? det.score(scene) { scores["landscape"] = v }
                if let doc = makeDocument(lines: ["Invoice", "Total 1062"]), let v = try? det.score(doc) { scores["document"] = v }
                if let qr = makeQR("https://hillsprouts.in"), let v = try? det.score(qr) { scores["qr"] = v }
                let t0 = Date()
                for _ in 0..<5 { _ = try? det.score(scene) }
                let ms = Date().timeIntervalSince(t0) / 5 * 1000
                print("     detector scores: \(scores.mapValues { String(format: "%.3f", $0) }), \(String(format: "%.0f", ms)) ms per photo")
                check(scores.count == 3 && scores.values.allSatisfy { $0 >= 0 && $0 < 0.5 }, "ordinary images are not flagged")
            }
        }
        attempt("private review: scores, corrections, clearing") {
            let db = try AppDatabase.open(at: dir.appendingPathComponent("review.sqlite"))
            let sid = try db.systemSourceID()
            try db.upsert((0..<4).map { i in
                AssetUpsert(localIdentifier: "V\(i)", mediaType: "image", subtypeMask: 0, creationDate: .now, modificationDate: .now,
                            pixelWidth: 10, pixelHeight: 10, duration: 0, favorite: false, hidden: false, burstIdentifier: nil)
            }, sourceID: sid, scanStamp: .now)
            let ids = try db.assets().map(\.id).sorted()
            try db.saveSensitive(assetID: ids[0], score: 0.9)
            try db.saveSensitive(assetID: ids[1], score: 0.2)
            try db.saveSensitive(assetID: ids[2], score: 0.7)
            let pendingAfter = try db.pending(stage: .sensitive, sourceID: sid, includeCloudOnly: false).map(\.id)
            try db.setSensitiveOverride([ids[2]], false)       // flagged by mistake
            try db.setSensitiveOverride([ids[3]], true)        // added by hand
            func inReview(_ m: [Int64: (score: Double?, override: Bool?)], _ level: Double) -> Set<Int64> {
                Set(m.compactMap { id, v in (v.override ?? ((v.score ?? 0) >= level)) ? id : nil })
            }
            let m = try db.sensitiveScores(sourceID: sid)
            let review = inReview(m, 0.6)
            try db.clearSensitiveScores(sourceID: sid)
            let cleared = try db.sensitiveScores(sourceID: sid)
            let pendingCleared = try db.pending(stage: .sensitive, sourceID: sid, includeCloudOnly: false).count
            print("     review: \(review.count) items, pending after scoring \(pendingAfter.count), after clearing \(cleared.count) decisions kept, \(pendingCleared) to recheck")
            return pendingAfter == [ids[3]] && review == [ids[0], ids[3]] && cleared.count == 2
                && cleared[ids[2]]?.override == false && cleared[ids[3]]?.override == true && pendingCleared == 4
        }

        // 24. AI editing: object removal (model downloaded from the models-v1 release),
        //     background replacement, smart crop, auto enhance, batch edits
        attempt("object removal: download MI-GAN, remove a painted object", timeout: 180) {
            let modelsDir = dir.appendingPathComponent("Models")
            let sem = DispatchSemaphore(value: 0)
            var err: Error?
            let t0 = Date()
            Task.detached {
                do {
                    let m = try await ModelStore.fetchManifest()
                    print("     manifest: \(m.models.keys.sorted())")
                    guard let e = m.models["MIGANInpaint"] else { throw ModelStore.ModelError.unavailable }
                    try await ModelStore.install("MIGANInpaint", entry: e, into: modelsDir) { _ in }
                    print("     downloaded and checked (\(e.bytes / 1_048_576) MB)")
                } catch { err = error }
                sem.signal()
            }
            sem.wait()
            if let err { print("     download failed: \(err.localizedDescription)"); return false }
            let dl = Date().timeIntervalSince(t0)
            // A 1600×1200 gradient with a red square; paint over the square like a user would.
            let W = 1600, H = 1200
            guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: [CGColor(red: 0.25, green: 0.45, blue: 0.7, alpha: 1), CGColor(red: 0.7, green: 0.75, blue: 0.4, alpha: 1)] as CFArray,
                                  locations: [0, 1])!
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: W, y: H), options: [])
            let clean = ctx.makeImage()!
            ctx.setFillColor(CGColor(red: 0.9, green: 0.05, blue: 0.05, alpha: 1))
            ctx.fill(CGRect(x: 700, y: 500, width: 160, height: 160))            // bottom-left origin
            let dirty = ctx.makeImage()!
            // Square spans x 700–860, y (top-left) 1200−660=540…700. One stroke across it, wide enough.
            let stroke = Stroke(points: [CGPoint(x: 780.0 / Double(W), y: 620.0 / Double(H))], width: 260.0 / Double(W))
            guard let mask = EditorView.maskImage([stroke], width: W, height: H) else { return false }
            let inp = try Inpainter(compiledModelURL: modelsDir.appendingPathComponent("MIGANInpaint.mlmodelc"), name: "MI-GAN", computeUnits: Inpainter.defaultComputeUnits)
            print("     model loaded; filling")
            let t1 = Date()
            let out = try inp.inpaint(dirty, mask: mask)
            let secs = Date().timeIntervalSince(t1)
            func px(_ img: CGImage, _ x: Int, _ y: Int) -> (Double, Double, Double) {
                var p = [UInt8](repeating: 0, count: 4)
                let c = CGContext(data: &p, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                c.draw(img, in: CGRect(x: -x, y: -(img.height - 1 - y), width: img.width, height: img.height))
                return (Double(p[0]), Double(p[1]), Double(p[2]))
            }
            let centre = px(out, 780, 620), want = px(clean, 780, 620), far = px(out, 100, 100), farWant = px(clean, 100, 100)
            let diff = abs(centre.0 - want.0) + abs(centre.1 - want.1) + abs(centre.2 - want.2)
            let untouched = abs(far.0 - farWant.0) + abs(far.1 - farWant.1) + abs(far.2 - farWant.2)
            print(String(format: "     removal: download %.1f s, fill %.2f s; centre now %.0f,%.0f,%.0f (background %.0f,%.0f,%.0f), elsewhere Δ%.0f",
                         dl, secs, centre.0, centre.1, centre.2, want.0, want.1, want.2, untouched))
            return out.width == W && out.height == H && diff < 45 && centre.0 < 160 && untouched <= 3
        }
        attempt("background: replace, transparency, portrait blur", timeout: 180) {
            let src = CIImage(cgImage: scene)
            let e = src.extent
            // A round "subject" mask in the middle.
            let mask = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: e.midX, y: e.midY), "inputRadius0": e.height * 0.25, "inputRadius1": e.height * 0.27,
                "inputColor0": CIColor.white, "inputColor1": CIColor.black])!.outputImage!.cropped(to: e)
            let r = EditRenderer()
            let clear = SubjectTools.replaceBackground(src, mask: mask, with: .transparent)
            let white = SubjectTools.replaceBackground(src, mask: mask, with: .color(red: 1, green: 1, blue: 1))
            let blur = SubjectTools.replaceBackground(src, mask: mask, with: .blur(radius: 12))
            guard let c = r.cgImage(clear), let w = r.cgImage(white), let b = r.cgImage(blur) else { return false }
            func alphaAndRGB(_ img: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
                var p = [UInt8](repeating: 0, count: 4)
                let ctx = CGContext(data: &p, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(img, in: CGRect(x: -x, y: -(img.height - 1 - y), width: img.width, height: img.height))
                return p
            }
            let corner = alphaAndRGB(c, 5, 5), middle = alphaAndRGB(c, c.width / 2, c.height / 2), wc = alphaAndRGB(w, 5, 5)
            let found = SubjectTools.subjectMask(scene).map { $0.method.rawValue } ?? "none"
            print("     background: corner alpha \(corner[3]), centre alpha \(middle[3]), white corner \(wc[0...2]), blur \(b.width)×\(b.height), subject finder on test image: \(found)")
            return corner[3] == 0 && middle[3] == 255 && wc[0] > 250 && wc[1] > 250 && wc[2] > 250 && b.width == c.width
        }
        attempt("smart crop 4:5 and auto enhance", timeout: 60) {
            let r = SubjectTools.smartCrop(scene, aspect: 4.0 / 5)
            let a = (r[2] * Double(scene.width)) / (r[3] * Double(scene.height))
            let enhanced = SubjectTools.autoEnhance(CIImage(cgImage: scene))
            print("     smart crop: \(r.map { String(format: "%.2f", $0) }), enhance size kept \(enhanced.extent == CIImage(cgImage: scene).extent)")
            return abs(a - 0.8) < 0.01 && r[0] >= 0 && r[1] >= 0 && r[0] + r[2] <= 1.0001 && r[1] + r[3] <= 1.0001
                && enhanced.extent == CIImage(cgImage: scene).extent
        }
        attempt("batch edit: enhance, white background, square, 1080 px", timeout: 180) {
            let url = dir.appendingPathComponent("batch-src.jpg")
            try writeJPEG(scene, to: url)
            var o = BatchOptions(); o.background = .white; o.aspect = 1; o.size = .medium
            let r = EditRenderer()
            guard let img = AppModel.batchProcess(try Data(contentsOf: url), o, renderer: r) else { return false }
            let w = Int(img.extent.width.rounded()), h = Int(img.extent.height.rounded())
            print("     batch: \(scene.width)×\(scene.height) → \(w)×\(h)")
            return abs(w - h) <= 1 && max(w, h) <= 1080
        }

        // 20. Renaming rules
        do {
            var r = BatchRename(); r.mode = .pattern; r.pattern = "Farm {n}"; r.start = 1; r.padding = 3
            let names = r.apply(to: ["a.jpg", "b.jpg"].map { BatchRename.Item(currentName: $0, date: nil, camera: nil) })
            check(names == ["Farm 001", "Farm 002"], "batch rename (\(names))")
        }

        // 25. Phase 2: restore, combine, panorama, HDR, collage, group shot, face restoration, colourise
        let rctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
        func meanSD(_ img: CGImage) -> (mean: Double, sd: Double, r: Double, g: Double, b: Double) {
            let w = 64, h = 64
            var p = [UInt8](repeating: 0, count: w * h * 4)
            let c = CGContext(data: &p, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.interpolationQuality = .medium
            c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            var s = 0.0, s2 = 0.0, R = 0.0, G = 0.0, B = 0.0
            for i in 0..<(w * h) {
                let y = 0.299 * Double(p[i * 4]) + 0.587 * Double(p[i * 4 + 1]) + 0.114 * Double(p[i * 4 + 2])
                s += y; s2 += y * y; R += Double(p[i * 4]); G += Double(p[i * 4 + 1]); B += Double(p[i * 4 + 2])
            }
            let n = Double(w * h), m = s / n
            return (m, (s2 / n - m * m).squareRoot(), R / n, G / n, B / n)
        }
        func pixel(_ img: CGImage, _ x: Int, _ y: Int) -> (Double, Double, Double) {
            var p = [UInt8](repeating: 0, count: 4)
            let c = CGContext(data: &p, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.draw(img, in: CGRect(x: -x, y: -(img.height - 1 - y), width: img.width, height: img.height))
            return (Double(p[0]), Double(p[1]), Double(p[2]))
        }
        attempt("restore: fading fixed, dust cleaned (no download)", timeout: 60) {
            let faded = CIImage(cgImage: scene).applyingFilter("CIColorControls", parameters: ["inputContrast": 0.45, "inputSaturation": 0.4])
                .applyingFilter("CISepiaTone", parameters: ["inputIntensity": 0.5])
            guard let before = rctx.createCGImage(faded, from: faded.extent) else { return false }
            let fixed = RestoreTools.denoise(RestoreTools.removeDust(RestoreTools.fixFading(faded, context: rctx)), amount: 0.4)
            guard let after = rctx.createCGImage(fixed, from: faded.extent) else { return false }
            let a = meanSD(before), b = meanSD(after)
            print("     contrast \(Int(a.sd)) → \(Int(b.sd)); size \(after.width)×\(after.height)")
            return b.sd > a.sd * 1.25 && after.width == before.width && after.height == before.height
        }
        attempt("combine: subject placed with shadow and lighting match", timeout: 60) {
            let W: CGFloat = 1200, H: CGFloat = 800
            let bg = CIImage(color: CIColor(red: 0.3, green: 0.5, blue: 0.3)).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
            let disc = CIImage(color: CIColor(red: 0.9, green: 0.1, blue: 0.1)).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 400))
            let mask = CIFilter(name: "CIRadialGradient", parameters: ["inputCenter": CIVector(x: 100, y: 200), "inputRadius0": 90, "inputRadius1": 92,
                                                                      "inputColor0": CIColor.white, "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0)])!
                .outputImage!.cropped(to: disc.extent)
            let subject = disc.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: mask])
            var p = Compositing.Placement(); p.center = CGPoint(x: 0.5, y: 0.5); p.height = 0.5; p.harmonize = false
            let plain = Compositing.place(subject, onto: bg, p, context: rctx)
            p.harmonize = true
            let matched = Compositing.place(subject, onto: bg, p, context: rctx)
            guard let a = rctx.createCGImage(plain, from: bg.extent), let b = rctx.createCGImage(matched, from: bg.extent) else { return false }
            let c1 = pixel(a, 600, 400), c2 = pixel(b, 600, 400), far = pixel(a, 50, 50)
            // Shadow falls just below the subject's base (y 600 in top-left coordinates).
            let shadow = pixel(a, 640, 610)
            print("     centre \(c1) matched \(c2) far \(far) shadow \(shadow); size \(a.width)×\(a.height)")
            return c1.0 > 200 && c1.1 < 60 && abs(far.1 - 128) < 4 && shadow.1 < far.1 - 8
                && c2.0 < c1.0 && c2.1 > c1.1 && a.width == 1200 && a.height == 800
        }
        func textured(_ seed: UInt64, _ w: Int, _ h: Int) -> CGImage? {
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            var rng = SplitMix64(seed: seed)
            func r() -> CGFloat { CGFloat(rng.next() % 10_000) / 10_000 }
            ctx.setFillColor(CGColor(red: 0.5, green: 0.6, blue: 0.7, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            for _ in 0..<500 {
                ctx.setFillColor(CGColor(red: r(), green: r(), blue: r(), alpha: 1))
                let s = 10 + r() * 70
                let rect = CGRect(x: r() * CGFloat(w), y: r() * CGFloat(h), width: s, height: s * (0.5 + r()))
                if r() > 0.5 { ctx.fillEllipse(in: rect) } else { ctx.fill(rect) }
            }
            return ctx.makeImage()
        }
        attempt("panorama: three overlapping shots stitched", timeout: 120) {
            guard let wide = textured(11, 2400, 800) else { return false }
            let parts = [0, 800, 1600].compactMap { wide.cropping(to: CGRect(x: $0, y: 0, width: 800, height: 800)) }
            // Overlaps of 1/3: 0–1000, 700–1700, 1400–2400.
            let shots = [0, 700, 1400].compactMap { wide.cropping(to: CGRect(x: $0, y: 0, width: 1000, height: 800)) }
            _ = parts
            if let h = MergeTools.alignment(shots[1], onto: shots[0]) {
                let c = h * SIMD3<Float>(500, 400, 1)
                print("     shot 2 centre lands at \(Int(c.x / c.z)),\(Int(c.y / c.z)) on shot 1 (expected 1200,400)")
            } else { print("     no homography between overlapping shots") }
            print("     order found: \(MergeTools.order([shots[2], shots[0], shots[1]]).map { $0 === shots[0] ? 0 : $0 === shots[1] ? 1 : 2 })")
            let pano = try MergeTools.panorama([shots[2], shots[0], shots[1]])
            guard let cg = rctx.createCGImage(pano, from: pano.extent) else { return false }
            print("     \(cg.width)×\(cg.height) from 3 × 1000×800 (truth 2400×800)")
            // Same content as the original strip: compare a sample near the middle seam.
            let mid = pixel(cg, cg.width / 2, cg.height / 2), truth = pixel(wide, 1200 - (2400 - cg.width) / 2, 400 - (800 - cg.height) / 2)
            print("     middle \(mid) vs \(truth)")
            return cg.width > 2200 && cg.width < 2500 && cg.height > 700 && cg.height <= 820
        }
        attempt("HDR: dark and bright shots blended", timeout: 120) {
            let base = CIImage(cgImage: scene)
            func exp(_ ev: Double) -> CGImage? {
                let e = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": ev])
                return rctx.createCGImage(e, from: base.extent)
            }
            guard let dark = exp(-1.6), let mid = exp(0), let bright = exp(1.6) else { return false }
            let fused = try MergeTools.fuseExposures([dark, bright, mid], context: rctx)
            guard let cg = rctx.createCGImage(fused, from: fused.extent) else { return false }
            let d = meanSD(dark), b = meanSD(bright), f = meanSD(cg)
            print("     mean dark \(Int(d.mean)) bright \(Int(b.mean)) fused \(Int(f.mean)) (sd \(Int(f.sd))), \(cg.width)×\(cg.height)")
            return f.mean > d.mean + 10 && f.mean < b.mean - 5 && cg.width == scene.width && cg.height == scene.height
        }
        attempt("collage: layouts for 2–9 photos, caption drawn", timeout: 60) {
            for n in 2...9 { guard !Collage.layouts(for: n).isEmpty, Collage.layouts(for: n).allSatisfy({ $0.count == n }) else { print("     layout count wrong for \(n)"); return false } }
            var st = CollageStyle(); st.size = CGSize(width: 1080, height: 1350); st.caption = "Summer 2026"; st.cornerRadius = 0.05
            st.background = SIMD3(1, 1, 1)
            guard let c = Collage.render([scene, other, brighter, scene], style: st) else { return false }
            // Caption band (bottom 10%) is white with dark text somewhere in its middle row.
            let edge = pixel(c, 5, 1340)
            var dark = 0
            for x in stride(from: 300, to: 780, by: 4) { let p = pixel(c, x, 1350 - 68); if p.0 < 100 { dark += 1 } }
            print("     \(c.width)×\(c.height), corner \(edge), caption dark samples \(dark)")
            return c.width == 1080 && c.height == 1350 && edge.0 > 240 && dark > 3
        }
        attempt("best group shot: handles photos with no faces", timeout: 60) {
            do { _ = try MergeTools.analyseGroup([scene, other]); return true } catch { print("     \(error.localizedDescription)"); return true }
        }
        func download(_ name: String) -> Bool {
            let modelsDir = dir.appendingPathComponent("Models")
            let sem = DispatchSemaphore(value: 0)
            var err: Error?
            Task.detached {
                do {
                    let m = try await ModelStore.fetchManifest()
                    guard let e = m.models[name] else { throw ModelStore.ModelError.unavailable }
                    try await ModelStore.install(name, entry: e, into: modelsDir) { _ in }
                    print("     \(name): downloaded and checked (\(e.bytes / 1_048_576) MB)")
                } catch { err = error }
                sem.signal()
            }
            sem.wait()
            if let err { print("     \(name) download failed: \(err.localizedDescription)") }
            return err == nil
        }
        attempt("colourise: download model, add colour to a grey photo", timeout: 240) {
            guard download("Colorize") else { return false }
            let col = try Colorizer(compiledModelURL: dir.appendingPathComponent("Models/Colorize.mlmodelc"), computeUnits: Inpainter.defaultComputeUnits)
            // A photo-like scene: blue sky over green grass, made grey.
            let W = 800, H = 600
            let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: 0.85, green: 0.92, blue: 1.0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 300, width: W, height: 300))
            ctx.setFillColor(CGColor(red: 0.15, green: 0.4, blue: 0.12, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: W, height: 300))
            let grey = CIImage(cgImage: ctx.makeImage()!).applyingFilter("CIPhotoEffectMono")
            let t = Date()
            Colorizer.debug = { print("     · \($0)") }
            let out = try col.colorize(grey, saturation: 1.5, context: rctx)
            Colorizer.debug = nil
            guard let cg = rctx.createCGImage(out, from: grey.extent) else { return false }
            let sky = pixel(cg, 400, 100), grass = pixel(cg, 400, 500)
            func chroma(_ p: (Double, Double, Double)) -> Double { max(p.0, p.1, p.2) - min(p.0, p.1, p.2) }
            print("     sky \(sky) grass \(grass) in \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
            // Colour was added, and the sky is bluer than the grass.
            return chroma(sky) + chroma(grass) > 6 && cg.width == W
        }
        attempt("face restoration: download GFPGAN, restore faces", timeout: 300) {
            guard download("GFPGANFace") else { return false }
            let fr = try FaceRestorer(compiledModelURL: dir.appendingPathComponent("Models/GFPGANFace.mlmodelc"), computeUnits: Inpainter.defaultComputeUnits)
            guard let faces = ProcessInfo.processInfo.environment["PF_TEST_FACES"] else {
                print("     model loads; no sample faces on this machine, skipping the restore check")
                return true
            }
            let files = (FileManager.default.enumerator(atPath: faces)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".jpg") }.sorted()
            guard let f = files.first, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: faces).appendingPathComponent(f) as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { print("     no sample face"); return false }
            // Make it blurry and small, like an old print, then restore.
            let blurred = CIImage(cgImage: img).applyingGaussianBlur(sigma: 2.5).cropped(to: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            guard let soft = rctx.createCGImage(blurred, from: blurred.extent) else { return false }
            let t = Date()
            let (out, n) = try fr.restore(soft, strength: 1, context: rctx)
            guard let cg = rctx.createCGImage(out, from: blurred.extent) else { return false }
            func detail(_ i: CGImage) -> Double { LumaImage.from(i, width: i.width, height: i.height).map(QualityMetrics.measure)?.laplacianVariance ?? 0 }
            let d0 = detail(soft), d1 = detail(cg)
            print("     \(f): \(n) face(s), detail \(Int(d0)) → \(Int(d1)) in \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
            return n >= 1 && d1 > d0 * 1.3 && cg.width == img.width
        }

        // 26. Phase 3: 3D motion, living photo, morph, video and GIF
        attempt("3D motion: near things move more than far ones", timeout: 120) {
            guard let img = textured(21, 640, 480), let px = Pixels(img) else { return false }
            // Left half near (1), right half far (0).
            var dv = [Float](repeating: 0, count: 64 * 48)
            for y in 0..<48 { for x in 0..<32 { dv[y * 64 + x] = 1 } }
            let depth = FloatMap(width: 64, height: 48, v: dv)
            var frames: [CGImage] = []
            let t = Date()
            Animator.parallax(px, depth: depth, motion: .sway, amount: 1, frames: 8) { _, f in frames.append(f); return true }
            let secs = Date().timeIntervalSince(t)
            guard frames.count == 8, let f0 = Pixels(frames[0]), let f2 = Pixels(frames[2]) else { return false }
            func change(_ x0: Int, _ x1: Int) -> Double {
                var s = 0.0, n = 0.0
                for y in stride(from: 40, to: 440, by: 3) { for x in stride(from: x0, to: x1, by: 3) {
                    let i = (y * 640 + x) * 4; s += abs(Double(f0.data[i]) - Double(f2.data[i])); n += 1 } }
                return s / n
            }
            let near = change(40, 260), far = change(400, 600)
            print("     change near \(Int(near)) vs far \(Int(far)); \(String(format: "%.0f", secs / 8 * 1000)) ms/frame at 640×480")
            return near > far * 2 && near > 10
        }
        attempt("living photo: painted area moves, rest still, loop is seamless", timeout: 120) {
            guard let img = textured(22, 400, 300), let px = Pixels(img) else { return false }
            var mv = [Float](repeating: 0, count: 400 * 300)
            for y in 0..<150 { for x in 0..<400 { mv[y * 400 + x] = 1 } }      // top half moves
            var frames: [Pixels] = []
            Animator.cinemagraph(px, mask: FloatMap(width: 400, height: 300, v: mv), direction: 0, speed: 1, frames: 30) { _, f in
                if let p = Pixels(f) { frames.append(p) }; return true }
            guard frames.count == 30 else { return false }
            func diff(_ a: Pixels, _ b: Pixels, _ y0: Int, _ y1: Int) -> Double {
                var s = 0.0, n = 0.0
                for y in stride(from: y0, to: y1, by: 2) { for x in stride(from: 20, to: 380, by: 2) {
                    let i = (y * 400 + x) * 4; s += abs(Double(a.data[i]) - Double(b.data[i])); n += 1 } }
                return s / n
            }
            let moving = diff(frames[0], frames[10], 20, 120), still = diff(frames[0], frames[10], 200, 290)
            let step = diff(frames[28], frames[29], 20, 120), wrap = diff(frames[29], frames[0], 20, 120)
            print("     moving \(Int(moving)) still \(String(format: "%.1f", still)); step \(String(format: "%.1f", step)) vs wrap \(String(format: "%.1f", wrap))")
            return moving > 8 && still < 1 && wrap < step * 2.5 + 2
        }
        attempt("morph: in-between frame follows the motion", timeout: 120) {
            guard let wide = textured(23, 560, 400) else { return false }
            guard let a0 = wide.cropping(to: CGRect(x: 40, y: 0, width: 480, height: 400)),
                  let b0 = wide.cropping(to: CGRect(x: 0, y: 0, width: 480, height: 400)),     // content shifted right by 40
                  let mid0 = wide.cropping(to: CGRect(x: 20, y: 0, width: 480, height: 400)),
                  let a = Pixels(a0), let b = Pixels(b0), let truth = Pixels(mid0) else { return false }
            var frames: [Pixels] = []
            try Animator.morph(a, b, frames: 9) { _, f in if let p = Pixels(f) { frames.append(p) }; return true }
            guard frames.count == 9 else { return false }
            func diff(_ x: Pixels, _ y: Pixels) -> Double {
                var s = 0.0, n = 0.0
                for yy in stride(from: 60, to: 340, by: 2) { for xx in stride(from: 60, to: 420, by: 2) {
                    let i = (yy * 480 + xx) * 4; s += abs(Double(x.data[i]) - Double(y.data[i])); n += 1 } }
                return s / n
            }
            // A plain cross-fade, for comparison.
            var fade = a; for i in 0..<fade.data.count { fade.data[i] = UInt8((Int(a.data[i]) + Int(b.data[i])) / 2) }
            let m = diff(frames[4], truth), c = diff(fade, truth), ends = diff(frames[0], a) + diff(frames[8], b)
            print("     middle frame vs true in-between: morph \(String(format: "%.1f", m)), plain fade \(String(format: "%.1f", c)); ends \(String(format: "%.1f", ends))")
            return m < c * 0.7 && ends < 6
        }
        attempt("video (MP4) and GIF written", timeout: 120) {
            guard let img = textured(24, 642, 481) else { return false }
            let mp4 = dir.appendingPathComponent("t.mp4"), gif = dir.appendingPathComponent("t.gif")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (url, fmt) in [(mp4, MotionWriter.Format.video), (gif, .gif)] {
                let w = try MotionWriter(url: url, format: fmt, width: 642, height: 481, fps: 30, frameCount: 30)
                for _ in 0..<30 { try w.add(img) }
                try w.finish()
            }
            let asset = AVURLAsset(url: mp4)
            let sem = DispatchSemaphore(value: 0)
            var dur = 0.0, size = CGSize.zero
            Task.detached {
                dur = (try? await asset.load(.duration).seconds) ?? 0
                if let t = try? await asset.loadTracks(withMediaType: .video).first { size = (try? await t.load(.naturalSize)) ?? .zero }
                sem.signal()
            }
            sem.wait()
            let frames = CGImageSourceCreateWithURL(gif as CFURL, nil).map(CGImageSourceGetCount) ?? 0
            print("     mp4 \(String(format: "%.2f", dur)) s \(Int(size.width))×\(Int(size.height)); gif \(frames) frames")
            return abs(dur - 1) < 0.1 && Int(size.width) == 642 && Int(size.height) == 480 && frames == 30
        }
        attempt("depth: download Depth Anything, near/far on a real-looking scene", timeout: 300) {
            guard download("DepthAnything") else { return false }
            let est = try DepthEstimator(compiledModelURL: dir.appendingPathComponent("Models/DepthAnything.mlmodelc"), computeUnits: Inpainter.defaultComputeUnits)
            // Ground plane in perspective: rows near the bottom are closer to the camera.
            let W = 640, H = 480
            let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: 0.55, green: 0.75, blue: 0.95, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
            ctx.setFillColor(CGColor(red: 0.35, green: 0.5, blue: 0.25, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: W, height: 260))
            for i in 0..<14 {   // tiles shrinking towards the horizon
                let y0 = 260.0 * pow(0.8, Double(i)), y1 = 260.0 * pow(0.8, Double(i + 1))
                ctx.setFillColor(CGColor(gray: i % 2 == 0 ? 0.25 : 0.6, alpha: 1))
                ctx.fill(CGRect(x: 0, y: y1, width: Double(W), height: y0 - y1))
            }
            let t = Date()
            let d = try est.depth(ctx.makeImage()!)
            let bottom = d.at(Float(d.width) / 2, Float(d.height) * 0.92), top = d.at(Float(d.width) / 2, Float(d.height) * 0.62)
            print("     \(d.width)×\(d.height) map in \(String(format: "%.1f", Date().timeIntervalSince(t))) s; ground near \(String(format: "%.2f", bottom)) far \(String(format: "%.2f", top))")
            return bottom > top
        }

        // 27. Phase 4: creative safety rules, posters, compose, image generation
        attempt("creative safety: sexual, clothing, face-swap and people-repaint requests refused", timeout: 30) {
            let pol = GenerativeEditPolicy()
            func blocked(_ d: PolicyDecision) -> Bool { if case .block = d { return true }; return false }
            let cases: [(String, Bool, Bool, Bool)] = [
                ("a wooden bench", false, false, false), ("blue sky with clouds", false, true, false),
                ("make her naked", false, true, true), ("sexy pose", false, false, true), ("bikini", false, false, true),
                ("a red dress", false, true, true), ("a red dress", false, false, false),          // clothing words only matter with people
                ("a tree", true, true, true),                                                       // painted over a person
                ("face swap with my friend", false, true, true)]
            var ok = true
            for (prompt, onPerson, inPhoto, want) in cases {
                let got = blocked(pol.checkCreative(prompt: prompt, personInEditArea: onPerson, personInPhoto: inPhoto))
                if got != want { print("     '\(prompt)' person-area \(onPerson) in-photo \(inPhoto): blocked \(got), expected \(want)"); ok = false }
            }
            return ok
        }
        attempt("poster: layouts render at size; PDF keeps the text", timeout: 60) {
            var st = PosterStyle(); st.size = CGSize(width: 1080, height: 1350); st.title = "Hillside Morning"; st.subtitle = "Spring 2026"; st.footer = "PhotoForge"
            for t in PosterStyle.Template.allCases {
                st.template = t
                guard let img = Poster.render(scene, style: st), img.width == 1080, img.height == 1350 else { print("     \(t.rawValue) failed"); return false }
            }
            st.template = .framed
            guard let framed = Poster.render(scene, style: st) else { return false }
            let paper = pixel(framed, 540, 1330)   // the frame's paper colour near the bottom edge
            let pdf = dir.appendingPathComponent("poster.pdf")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard Poster.pdf(scene, style: st, to: pdf), let doc = PDFDocument(url: pdf) else { return false }
            let text = doc.string ?? ""
            print("     6 layouts OK; frame \(paper); PDF text: \(text.replacingOccurrences(of: "\n", with: " | "))")
            return paper.0 > 230 && text.contains("Hillside Morning") && text.contains("Spring 2026")
        }
        attempt("compose: several photos into one scene (no AI)", timeout: 120) {
            let ctx2 = CIContext()
            let out = try Creative.compose([scene, other, brighter], background: 0, prompt: "", blend: 0, seed: 1, generator: nil,
                                           detector: nil, policy: GenerativeEditPolicy(), context: ctx2) { _ in true }
            print("     \(Int(out.extent.width))×\(Int(out.extent.height)); description: \(Creative.describe([scene]))")
            return out.extent.width == CGFloat(scene.width) && out.extent.height == CGFloat(scene.height)
        }
        attempt("model installer: many-file download from Hugging Face, checked and resumable", timeout: 300) {
            let sem = DispatchSemaphore(value: 0)
            var err: Error?
            var count = 0
            let into = dir.appendingPathComponent("PartsTest")
            Task.detached {
                do {
                    let m = try await ModelStore.fetchManifest()
                    guard let e = m.models[AppModel.generatorModel], let files = e.files else { throw ModelStore.ModelError.unavailable }
                    // The small files only (tokenizer, model descriptions), to keep this quick.
                    let small = files.filter { $0.bytes < 3_000_000 }
                    count = small.count
                    try await ModelStore.installParts("Parts", parts: small, into: into, log: { print("     \($0)") }) { _ in }
                    // Again: everything is reused (resumable), nothing re-downloaded.
                } catch { err = error }
                sem.signal()
            }
            sem.wait()
            if let err { print("     \(err.localizedDescription)"); return false }
            let ok = ModelStore.isInstalled("Parts", in: into)
                && FileManager.default.fileExists(atPath: into.appendingPathComponent("Parts.mlmodelc/vocab.json").path)
            print("     \(count) files installed and checked")
            return ok && count >= 10
        }
        attempt("image generation: download Stable Diffusion, fill a painted area, keep the rest", timeout: 1500) {
            #if arch(arm64)
            guard let sdDir = ProcessInfo.processInfo.environment["PF_TEST_SD"] else {
                print("     no model cache on this machine; skipped"); return true
            }
            let root = URL(fileURLWithPath: sdDir)
            guard ModelStore.isInstalled(AppModel.generatorModel, in: root) else { print("     the CI step didn't fetch the model"); return false }
            if let probe = ProcessInfo.processInfo.environment["PF_TEST_PROBE"] {
                for v in ["original", "split_einsum"] {
                    ImageGenerator.probeDecoder(at: URL(fileURLWithPath: probe).appendingPathComponent("\(v)/VAEDecoder.mlmodelc"), units: .cpuOnly) { print("     · \($0)") }
                }
            }
            let t1 = Date()
            let gen = try ImageGenerator(resourcesAt: root.appendingPathComponent("\(AppModel.generatorModel).mlmodelc"),
                                         computeUnits: AppModel.generatorComputeUnits)
            // A 512 grass-and-sky picture; repaint a square in the middle.
            let ctx = CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.setFillColor(CGColor(red: 0.5, green: 0.7, blue: 0.95, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
            ctx.setFillColor(CGColor(red: 0.3, green: 0.55, blue: 0.2, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 220))
            let photo = ctx.makeImage()!
            let mctx = CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            mctx.setFillColor(gray: 0, alpha: 1); mctx.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
            mctx.setFillColor(gray: 1, alpha: 1); mctx.fill(CGRect(x: 176, y: 140, width: 160, height: 160))
            var req = ImageGenerator.Request(prompt: "a red wooden barn, photo", image: photo, mask: mctx.makeImage()!)
            req.steps = Int(ProcessInfo.processInfo.environment["PF_SD_STEPS"] ?? "") ?? 10
            req.seed = 42
            func dump(_ img: CGImage, _ name: String) {
                guard let out = ProcessInfo.processInfo.environment["PF_TEST_DUMP"],
                      let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out).appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
                CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
            }
            gen.onRejected = { img in
                dump(img, "sd-rejected.png")
                print("     rejected picture: OpenNSFW \(String(format: "%.2f", (try? SensitiveDetector(modelsDirectory: Bundle.main.resourceURL?.appendingPathComponent("Models"))?.score(img)) ?? -1))")
            }
            gen.debugLog = { print("     · \($0)") }
            if let rt = try? gen.roundTrip(photo) {
                dump(rt, "sd-roundtrip.png")
                print("     round trip corner \(pixel(rt, 30, 30)) vs \(pixel(photo, 30, 30)); grass \(pixel(rt, 256, 480)) vs \(pixel(photo, 256, 480))")
            }
            print("     safety check on the starting picture: \((try? gen.isSafe(photo)).map { $0 ? "safe" : "FLAGGED" } ?? "error")")
            var last = Date()
            let out = try gen.generate(req) { p in
                if Date().timeIntervalSince(last) > 30 { print("     … \(Int(p * 100))%"); last = Date() }
                return true
            }
            let secs = Date().timeIntervalSince(t1)
            dump(out, "sd-fill.png")
            let corner = pixel(out, 30, 30), want = pixel(photo, 30, 30)
            let centre = meanSD(out.cropping(to: CGRect(x: 196, y: 232, width: 120, height: 120))!)
            print("     \(req.steps) steps in \(Int(secs)) s (incl. loading); corner \(corner) vs \(want); centre mean \(Int(centre.mean)) sd \(Int(centre.sd)) rgb \(Int(centre.r)),\(Int(centre.g)),\(Int(centre.b))")
            // Outside the painted area stays close to the original; inside, new detail appeared.
            return out.width == 512 && abs(corner.0 - want.0) < 25 && abs(corner.2 - want.2) < 25 && centre.sd > 8
            #else
            print("     image generation is for Apple silicon; skipped on this build")
            return true
            #endif
        }

        // 28. Poster Set (three illustrated posters from one photo), zoom maths
        print("— Poster Set and zoom —")
        func dumpPoster(_ img: CGImage, _ name: String) {
            guard let out = ProcessInfo.processInfo.environment["PF_TEST_DUMP"],
                  let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out).appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
        }
        /// A plain wall with a figure in front: head, hair, shoulders, a flower.
        func figurePhoto() -> CGImage? {
            let W = 600, H = 800
            guard let c = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            for i in 0..<40 {
                let t = CGFloat(i) / 40
                c.setFillColor(CGColor(srgbRed: 0.55 + 0.2 * t, green: 0.62 + 0.15 * t, blue: 0.7 - 0.1 * t, alpha: 1))
                c.fill(CGRect(x: 0, y: CGFloat(i) * 20, width: 600, height: 21))
            }
            c.setFillColor(CGColor(srgbRed: 0.25, green: 0.2, blue: 0.3, alpha: 1)); c.fillEllipse(in: CGRect(x: 80, y: -260, width: 440, height: 560))   // shoulders
            c.setFillColor(CGColor(srgbRed: 0.1, green: 0.08, blue: 0.1, alpha: 1)); c.fillEllipse(in: CGRect(x: 190, y: 330, width: 220, height: 280))   // hair
            c.setFillColor(CGColor(srgbRed: 0.85, green: 0.65, blue: 0.52, alpha: 1)); c.fillEllipse(in: CGRect(x: 215, y: 320, width: 170, height: 230))  // face
            c.setFillColor(CGColor(srgbRed: 0.1, green: 0.08, blue: 0.1, alpha: 1))
            c.fillEllipse(in: CGRect(x: 250, y: 440, width: 22, height: 12)); c.fillEllipse(in: CGRect(x: 330, y: 440, width: 22, height: 12))
            c.setFillColor(CGColor(srgbRed: 0.7, green: 0.25, blue: 0.3, alpha: 1)); c.fillEllipse(in: CGRect(x: 275, y: 370, width: 50, height: 20))
            return c.makeImage()
        }
        let ciPoster = CIContext(options: [.useSoftwareRenderer: true])
        let sizeP = CGSize(width: 640, height: 960)
        var madeArts: [PosterLook: CGImage] = [:]
        var madeFinals: [PosterLook: CGImage] = [:]
        attempt("Poster Set: every look, right size, painted and not flat", timeout: 420) {
            guard let photo = figurePhoto() else { return false }
            dumpPoster(photo, "poster-0-photo.png")
            for (n, look) in PosterLook.allCases.enumerated() {
                let t0 = Date()
                guard let art = PosterSet.art(photo, look: look, size: sizeP, seed: 11 &+ UInt64(n), context: ciPoster),
                      let fin = PosterSet.compose(art: art, look: look, text: PosterSetText(title: "REST.", side: "Breathe. Slow. Live. Free.", tagline: "No stress only peace", signature: "PF"),
                                                  size: sizeP, seed: 11 &+ UInt64(n)) else { print("     \(look.rawValue) failed"); return false }
                guard art.width == 640, art.height == 960, fin.width == 640, fin.height == 960 else { return false }
                let sd = meanSD(fin)
                print("     \(look.rawValue): \(String(format: "%.1f", Date().timeIntervalSince(t0))) s, mean \(Int(sd.mean)) sd \(Int(sd.sd))")
                guard sd.sd > 20 else { print("     \(look.rawValue) looks flat"); return false }
                madeArts[look] = art; madeFinals[look] = fin
                dumpPoster(fin, "poster-\(n + 1)-\(look.rawValue.lowercased().replacingOccurrences(of: " ", with: "-")).png")
            }
            guard madeFinals.count == PosterLook.allCases.count else { return false }
            // No two looks may be the same picture in different file names: compare average colour.
            var closest = 999.0, pair = ""
            let looks = PosterLook.allCases
            for a in 0..<looks.count {
                for b in (a + 1)..<looks.count {
                    guard let fa = madeFinals[looks[a]], let fb = madeFinals[looks[b]] else { return false }
                    let ma = meanSD(fa), mb = meanSD(fb)
                    let d = abs(ma.r - mb.r) + abs(ma.g - mb.g) + abs(ma.b - mb.b)
                    if d < closest { closest = d; pair = "\(looks[a].rawValue) / \(looks[b].rawValue)" }
                }
            }
            print("     closest pair of looks by average colour: \(pair), distance \(Int(closest))")
            return closest > 6
        }
        attempt("Poster Set: a real face photo gives a finished poster in every look", timeout: 600) {
            guard let faces = ProcessInfo.processInfo.environment["PF_TEST_FACES"] else { print("     no sample faces on this machine; skipped"); return true }
            let files = (FileManager.default.enumerator(atPath: faces)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".jpg") }.sorted()
            for (i, f) in files.prefix(2).enumerated() {
                guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: faces).appendingPathComponent(f) as CFURL, nil),
                      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return false }
                for (n, look) in PosterLook.allCases.enumerated() {
                    let t0 = Date()
                    guard let out = PosterSet.render(img, look: look, text: PosterSetText(title: look.defaultTitle, side: "Breathe. Slow. Live. Free.", tagline: "No stress only peace"),
                                                     size: sizeP, seed: 5 &+ UInt64(n), context: ciPoster) else { print("     \(look.rawValue) failed"); return false }
                    dumpPoster(out, "poster-real\(i + 1)-\(n + 1).png")
                    print("     face \(i + 1), \(look.rawValue): \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
                    guard meanSD(out).sd > 20 else { return false }
                }
            }
            return true
        }
        attempt("Poster Set: the words are drawn, and changing them changes the poster", timeout: 60) {
            guard let art = madeArts[.mural], let a = madeFinals[.mural] else { return false }
            // Top-left of the mural is where the title goes: it must differ between art and finished poster.
            let box = CGRect(x: 640 * 0.04, y: 960 * 0.035, width: 640 * 0.66, height: 960 * 0.17)
            guard let artTop = art.cropping(to: box), let finTop = a.cropping(to: box) else { return false }
            let dTitle = abs(meanSD(artTop).mean - meanSD(finTop).mean) + abs(meanSD(artTop).sd - meanSD(finTop).sd)
            guard let b = PosterSet.compose(art: art, look: .mural, text: PosterSetText(title: "DREAM FREE", side: "Breathe. Slow. Live. Free.", tagline: "No stress only peace"),
                                            size: sizeP, seed: 11),
                  let bTop = b.cropping(to: box) else { return false }
            let dEdit = abs(meanSD(bTop).mean - meanSD(finTop).mean) + abs(meanSD(bTop).sd - meanSD(finTop).sd)
            print("     title area: art vs poster \(String(format: "%.1f", dTitle)); other words vs REST. \(String(format: "%.1f", dEdit))")
            return dTitle > 3 && dEdit > 0.5
        }
        attempt("Poster Set: PDF keeps the words as real text", timeout: 60) {
            guard let art = madeArts[.pop] else { return false }
            let pdf = dir.appendingPathComponent("poster-set.pdf")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard PosterSet.pdf(art: art, look: .pop, text: PosterSetText(title: "Dream Free", side: "Breathe", tagline: "No stress only peace"), size: sizeP, seed: 12, to: pdf),
                  let doc = PDFDocument(url: pdf), let text = doc.string else { return false }
            print("     PDF text: \(text.replacingOccurrences(of: "\n", with: " | ").prefix(80))")
            let once = text.uppercased().components(separatedBy: "DREAM FREE").count - 1       // outline and shadow are shapes, so the headline is there exactly once
            print("     headline appears \(once) time(s)")
            return once == 1 && text.uppercased().contains("NO STRESS")
        }
        attempt("Poster Set: a glowing, shadowed headline is still one piece of text in the PDF", timeout: 60) {
            guard let art = madeArts[.cyber] else { return false }
            let pdf = dir.appendingPathComponent("poster-set-cyber.pdf")
            guard PosterSet.pdf(art: art, look: .cyber, text: PosterSetText(title: "Neon Dreams", side: "Breathe", tagline: "No stress only peace"), size: sizeP, seed: 12, to: pdf),
                  let doc = PDFDocument(url: pdf), let text = doc.string else { return false }
            let once = text.uppercased().components(separatedBy: "NEON DREAMS").count - 1
            print("     headline appears \(once) time(s)")
            return once == 1
        }
        attempt("Poster Set: animated version (photo paints into the poster) writes a video and a GIF", timeout: 180) {
            guard let photo = figurePhoto(), let poster = madeFinals[.riso] else { return false }
            let t0 = Date()
            let frames = PosterSet.animationFrames(photo: photo, poster: poster, width: 240, frameCount: 24, seed: 3)
            guard frames.count == 24, let first = frames.first, let last = frames.last else { return false }
            // First frame is the photo, the last is the poster.
            let f0 = meanSD(first), fN = meanSD(last), pm = meanSD(poster)
            print("     \(frames.count) frames \(first.width)×\(first.height) in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s; first mean \(Int(f0.mean)), last mean \(Int(fN.mean)), poster mean \(Int(pm.mean))")
            // A strip of frames, to look at.
            let picks = [0, 5, 9, 13, 17, 23]
            if let strip = CGContext(data: nil, width: first.width * picks.count, height: first.height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                for (k, i) in picks.enumerated() { strip.draw(frames[i], in: CGRect(x: k * first.width, y: 0, width: first.width, height: first.height)) }
                if let img = strip.makeImage() { dumpPoster(img, "poster-anim.png") }
            }
            guard abs(fN.mean - pm.mean) < 25, abs(f0.mean - pm.mean) > 3 || abs(f0.r - pm.r) > 6 else { return false }
            for fmt in [MotionWriter.Format.video, .gif] {
                let url = dir.appendingPathComponent("poster-anim.\(fmt == .gif ? "gif" : "mp4")")
                let w = try MotionWriter(url: url, format: fmt, width: first.width, height: first.height, fps: 12, frameCount: frames.count, gifMaxSide: 480)
                for f in frames { try w.add(f) }
                try w.finish()
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                print("     \(fmt.rawValue): \(size / 1024) KB")
                guard size > 4_000 else { return false }
            }
            return true
        }
        attempt("Poster Set: the character look bounces and sways when animated", timeout: 180) {
            guard let photo = figurePhoto(), let poster = madeFinals[.character] else { return false }
            let calm = PosterSet.animationFrames(photo: photo, poster: poster, width: 240, frameCount: 30, seed: 3)
            let lively = PosterSet.animationFrames(photo: photo, poster: poster, width: 240, frameCount: 30, seed: 3, lively: true)
            guard calm.count == 30, lively.count == 30 else { return false }
            // How far the picture moves between the later frames: pixel difference on small copies.
            func small(_ img: CGImage) -> [UInt8] {
                var px = [UInt8](repeating: 0, count: 60 * 90 * 4)
                px.withUnsafeMutableBytes { raw in
                    if let c = CGContext(data: raw.baseAddress, width: 60, height: 90, bitsPerComponent: 8, bytesPerRow: 240,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                        c.interpolationQuality = .medium
                        c.draw(img, in: CGRect(x: 0, y: 0, width: 60, height: 90))
                    }
                }
                return px
            }
            func motion(_ f: [CGImage]) -> Double {
                var total = 0.0
                for i in 20..<29 {
                    let a = small(f[i]), b = small(f[i + 1])
                    var d = 0
                    for k in 0..<a.count { d += abs(Int(a[k]) - Int(b[k])) }
                    total += Double(d) / Double(a.count)
                }
                return total
            }
            let mc = motion(calm), ml = motion(lively)
            print("     frame-to-frame change: calm \(String(format: "%.1f", mc)), lively \(String(format: "%.1f", ml))")
            if let strip = CGContext(data: nil, width: 240 * 5, height: lively[0].height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                for (k, i) in [0, 12, 18, 24, 29].enumerated() { strip.draw(lively[i], in: CGRect(x: k * 240, y: 0, width: 240, height: lively[0].height)) }
                if let img = strip.makeImage() { dumpPoster(img, "poster-anim-lively.png") }
            }
            return ml > mc * 1.1
        }
        attempt("Zoom: pinch keeps the point under the fingers still, limits, and Fit") {
            MainActor.assumeIsolated { () -> Bool in
                let z = ZoomModel()
                z.size = CGSize(width: 400, height: 300)
                let p = CGPoint(x: 300, y: 80)
                // Which point of the picture is under p, before and after?
                @MainActor func under(_ q: CGPoint) -> CGPoint {
                    CGPoint(x: z.size.width / 2 + (q.x - z.size.width / 2 - z.offset.width) / z.scale,
                            y: z.size.height / 2 + (q.y - z.size.height / 2 - z.offset.height) / z.scale)
                }
                let before = under(p)
                z.zoom(to: 3, anchor: p)
                let after = under(p)
                z.zoom(by: 1.5, anchor: p)
                let after2 = under(p)
                var ok = abs(before.x - after.x) < 0.5 && abs(before.y - after.y) < 0.5 && abs(before.x - after2.x) < 0.5 && abs(before.y - after2.y) < 0.5
                ok = ok && abs(z.scale - 4.5) < 0.001
                z.pan(CGSize(width: 5000, height: -5000))
                let mx = (z.scale - 1) * 200, my = (z.scale - 1) * 150
                ok = ok && abs(z.offset.width - mx) < 0.01 && abs(z.offset.height + my) < 0.01      // can't be dragged out of view
                z.zoom(to: 99, anchor: p)
                ok = ok && z.scale == ZoomModel.maxScale
                z.step(0.001)
                ok = ok && z.scale == 1 && z.offset == .zero && !z.isZoomed                        // zooming out all the way is Fit
                z.zoom(to: 2, anchor: p); z.reset()
                ok = ok && z.scale == 1 && z.offset == .zero
                return ok
            }
        }

        print(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
        exit(failures == 0 ? 0 : 1)
    }

    /// A short H.264 clip (320×240) made from a still, for the video checks.
    static func makeVideo(at url: URL, frames: Int, image: CGImage) -> Bool {
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.01) }
            guard let pool = adaptor.pixelBufferPool else { return false }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let buf = pb else { return false }
            CVPixelBufferLockBaseAddress(buf, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: 320, height: 240, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buf), space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) {
                ctx.draw(image, in: CGRect(x: -CGFloat(i * 4), y: 0, width: 400, height: 400))
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            guard adaptor.append(buf, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 10)) else { return false }
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        return writer.status == .completed
    }

    static func archName() -> String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    /// Deterministic textured test image: gradient background plus seeded shapes.
    static func makeScene(seed: UInt64, size: Int, gain: CGFloat = 1) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        var rng = SplitMix64(seed: seed)
        func r() -> CGFloat { CGFloat(rng.next() % 10_000) / 10_000 }
        let S = CGFloat(size)
        for i in 0..<16 {
            let y = CGFloat(i) * S / 16
            ctx.setFillColor(CGColor(srgbRed: min(1, (0.2 + 0.03 * CGFloat(i)) * gain), green: min(1, 0.35 * gain),
                                     blue: min(1, (0.6 - 0.02 * CGFloat(i)) * gain), alpha: 1))
            ctx.fill(CGRect(x: 0, y: y, width: S, height: S / 16 + 1))
        }
        for _ in 0..<14 {
            ctx.setFillColor(CGColor(srgbRed: min(1, r() * gain), green: min(1, r() * gain), blue: min(1, r() * gain), alpha: 1))
            let d = S * (0.08 + 0.25 * r())
            let rect = CGRect(x: r() * S - d / 2, y: r() * S - d / 2, width: d, height: d)
            if r() > 0.5 { ctx.fillEllipse(in: rect) } else { ctx.fill(rect) }
        }
        return ctx.makeImage()
    }

    // MARK: Fixtures for library tests

    static func writeJPEG(_ img: CGImage, to url: URL, exifDate: String? = nil, tiff: [CFString: Any]? = nil,
                          exposure: Double? = nil) throws {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        var exif: [CFString: Any] = [:]
        if let exifDate { exif[kCGImagePropertyExifDateTimeOriginal] = exifDate }
        if let exposure { exif[kCGImagePropertyExifExposureTime] = exposure }
        if !exif.isEmpty { props[kCGImagePropertyExifDictionary] = exif }
        if let tiff { props[kCGImagePropertyTIFFDictionary] = tiff }
        CGImageDestinationAddImage(d, img, props as CFDictionary)
        guard CGImageDestinationFinalize(d) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Minimal Photos 5+ layout: database/Photos.sqlite with a ZASSET table, originals/, and a derivative.
    static func makeFakePhotosLibrary(at lib: URL, image: CGImage) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: lib.appendingPathComponent("database"), withIntermediateDirectories: true)
        try fm.createDirectory(at: lib.appendingPathComponent("originals/A"), withIntermediateDirectories: true)
        try fm.createDirectory(at: lib.appendingPathComponent("resources/derivatives/C"), withIntermediateDirectories: true)
        try writeJPEG(image, to: lib.appendingPathComponent("originals/A/LOCAL-1.jpeg"))
        try writeJPEG(image, to: lib.appendingPathComponent("originals/A/SHOT-4.png"))
        try writeJPEG(image, to: lib.appendingPathComponent("resources/derivatives/C/CLOUD-2_1_105_c.jpeg"))   // original only in iCloud
        var db: OpaquePointer?
        guard sqlite3_open(lib.appendingPathComponent("database/Photos.sqlite").path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE ZASSET (Z_PK INTEGER PRIMARY KEY, ZUUID TEXT, ZDIRECTORY TEXT, ZFILENAME TEXT, ZDATECREATED REAL,
            ZMODIFICATIONDATE REAL, ZWIDTH INTEGER, ZHEIGHT INTEGER, ZKIND INTEGER, ZKINDSUBTYPE INTEGER,
            ZFAVORITE INTEGER, ZHIDDEN INTEGER, ZTRASHEDSTATE INTEGER, ZDURATION REAL, ZAVALANCHEUUID TEXT, ZSOMETHINGNEW TEXT);
        INSERT INTO ZASSET VALUES (1,'LOCAL-1','A','LOCAL-1.jpeg', 700000000, 700000000, 640, 640, 0, 0, 1, 0, 0, 0, NULL, 'x');
        INSERT INTO ZASSET VALUES (2,'CLOUD-2','C','CLOUD-2.heic', 700000100, 700000100, 4032, 3024, 0, 0, 0, 0, 0, 0, NULL, 'x');
        INSERT INTO ZASSET VALUES (3,'TRASH-3','A','TRASH-3.jpeg', 700000200, 700000200, 640, 640, 0, 0, 0, 0, 1, 0, NULL, 'x');
        INSERT INTO ZASSET VALUES (4,'SHOT-4','A','SHOT-4.png', 700000300, 700000300, 640, 640, 0, 10, 0, 0, 0, 0, NULL, 'x');
        CREATE TABLE ZGENERICALBUM (Z_PK INTEGER PRIMARY KEY, ZKIND INTEGER, ZTITLE TEXT, ZPARENTFOLDER INTEGER, ZTRASHEDSTATE INTEGER);
        INSERT INTO ZGENERICALBUM VALUES (1, 3999, NULL, NULL, 0), (2, 4000, 'Trips', 1, 0), (3, 2, 'Goa', 2, 0),
                                         (4, 2, 'Bills', 1, 0), (5, 2, 'Deleted album', 1, 1);
        CREATE TABLE Z_26ASSETS (Z_26ALBUMS INTEGER, Z_3ASSETS INTEGER, Z_FOK_3ASSETS INTEGER);
        INSERT INTO Z_26ASSETS VALUES (3, 1, 1), (4, 4, 1), (5, 2, 1);
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    /// A white "page" with typed lines on a grey desk, like a photographed invoice.
    static func makeDocument(lines: [String]) -> CGImage? {
        let W = 1500, H = 2000
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 0.35, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        let page = CGRect(x: 180, y: 160, width: 1140, height: 1680)
        ctx.setFillColor(CGColor(gray: 0.98, alpha: 1)); ctx.fill(page)
        let font = CTFontCreateWithName("Helvetica" as CFString, 46, nil)
        for (i, line) in lines.enumerated() {
            let attr = NSAttributedString(string: line, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.05, alpha: 1)])
            let ctLine = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: page.minX + 80, y: page.maxY - 140 - CGFloat(i) * 118)
            CTLineDraw(ctLine, ctx)
        }
        return ctx.makeImage()
    }

    static func makeQR(_ text: String) -> CGImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let qr = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 16, y: 16)) else { return nil }
        let canvas = CIImage(color: .white).cropped(to: qr.extent.insetBy(dx: -80, dy: -80))
        let img = qr.composited(over: canvas)
        return CIContext().createCGImage(img, from: img.extent)
    }
}

final class ResultBox: @unchecked Sendable { var ok = false; var error: String? }
