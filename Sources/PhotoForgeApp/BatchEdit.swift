import SwiftUI
import AppKit
import CoreImage
import UniformTypeIdentifiers
import PFCore
import PFDatabase
import PFEditing
import PFVision

/// Edits applied to many photos at once.
struct BatchOptions: Equatable, Sendable {
    enum Background: String, CaseIterable, Identifiable, Sendable {
        case keep = "Keep", white = "White", transparent = "Remove (see-through)", blur = "Portrait blur"
        var id: String { rawValue }
    }
    enum Size: Int, CaseIterable, Identifiable, Sendable {
        case original = 0, large = 2048, medium = 1080
        var id: Int { rawValue }
        var label: String { self == .original ? "Original size" : "Longest side \(rawValue) px" }
    }
    var autoEnhance = true
    var background: Background = .keep
    var aspect: Double? = nil
    var smartCrop = true
    var size: Size = .original
    var removeLocation = true

    var savesPNG: Bool { background == .transparent }
}

extension AppModel {
    /// Applies `o` to one photo. Pure work; safe off the main thread.
    nonisolated static func batchProcess(_ data: Data, _ o: BatchOptions, renderer: EditRenderer, maxPreview: CGFloat? = nil) -> CIImage? {
        guard var img = EditRenderer.image(from: data) else { return nil }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        if let m = maxPreview {
            let s = min(1, m / max(img.extent.width, img.extent.height))
            img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        if o.autoEnhance { img = SubjectTools.autoEnhance(img) }
        if o.background != .keep, let cg = renderer.cgImage(img), let mask = SubjectTools.subjectMask(cg)?.mask {
            let bg: SubjectTools.Background = switch o.background {
            case .white: .color(red: 1, green: 1, blue: 1)
            case .transparent: .transparent
            default: .blur(radius: 18 * Double(max(img.extent.width, img.extent.height)) / 1800)
            }
            img = SubjectTools.replaceBackground(img, mask: mask, with: bg)
        }
        if let a = o.aspect {
            var rect: [Double]
            if o.smartCrop, let small = renderer.cgImage(img, maxDimension: 800) {
                rect = SubjectTools.smartCrop(small, aspect: a)
            } else {
                let ia = Double(img.extent.width / img.extent.height)
                rect = a > ia ? [0, (1 - ia / a) / 2, 1, ia / a] : [(1 - a / ia) / 2, 0, a / ia, 1]
            }
            img = renderer.apply(CropSpec(rect: rect, angle: 0, flipH: false, flipV: false), to: img)
        }
        if o.size != .original {
            let s = min(1, CGFloat(o.size.rawValue) / max(img.extent.width, img.extent.height))
            if s < 1 { img = img.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1]) }
        }
        return img
    }

    /// Runs the batch: new copies in the library (album “PhotoForge Batch”) or files in `folder`.
    func runBatch(_ ids: [Int64], _ o: BatchOptions, folder: URL?) async {
        let rows = ids.compactMap { assetsByID[$0] }.filter { $0.mediaType == "image" }
        guard !rows.isEmpty else { banner = "There are no photos to edit (videos are skipped)."; return }
        var progress = ImportProgress(title: "Editing \(rows.count) photo\(rows.count == 1 ? "" : "s")", total: rows.count)
        progress.addedLabel = "done"
        importStatus = progress
        let renderer = self.renderer, source = mediaSource
        let type: UTType = o.savesPNG ? .png : .jpeg
        var used = Set<String>()
        for row in rows {
            if Task.isCancelled { break }
            do {
                let data = try await source.fullImageData(for: row.localIdentifier)
                let meta = EditRenderer.exportMetadata(from: data, stripAll: false, removeGPS: o.removeLocation)
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-batch-\(UUID().uuidString).\(type.preferredFilenameExtension!)")
                let ok: Bool = await Offload.run(.userInitiated) {
                    guard let img = Self.batchProcess(data, o, renderer: renderer) else { return false }
                    return (try? renderer.write(img, to: tmp, type: type, metadata: meta)) != nil
                }
                guard ok else { throw CocoaError(.fileWriteUnknown) }
                defer { try? FileManager.default.removeItem(at: tmp) }
                var name = BatchRename.stripExtension(row.displayName) + " (edited)." + type.preferredFilenameExtension!
                if let folder {
                    var n = 2
                    while used.contains(name.lowercased()) || FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
                        name = BatchRename.stripExtension(row.displayName) + " (edited \(n))." + type.preferredFilenameExtension!; n += 1
                    }
                    used.insert(name.lowercased())
                    try FileManager.default.copyItem(at: tmp, to: folder.appendingPathComponent(name))
                } else {
                    _ = try await saveDerivative(fileURL: tmp, suggestedName: name, album: "PhotoForge Batch")
                }
                progress.added += 1
            } catch {
                progress.failed += 1
            }
            progress.done += 1
            importStatus = progress
        }
        progress.running = false
        importStatus = progress
        db?.log("edit", "Batch edit: \(progress.added) of \(rows.count) photos (\(o.autoEnhance ? "enhance, " : "")background \(o.background.rawValue), \(o.aspect.map { String(format: "crop %.2f", $0) } ?? "no crop"), \(o.size.label))")
        banner = "Edited \(progress.added) of \(rows.count) photos" + (folder.map { " into “\($0.lastPathComponent)”." } ?? " — saved as new copies in the “PhotoForge Batch” album.")
        if let folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) } else { await syncLibrary() }
    }
}

struct BatchRequest: Identifiable {
    var id = UUID()
    var assetIDs: [Int64]
}

/// Three steps on one sheet: what to change, what size, where to save — with a preview.
struct BatchEditSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: BatchRequest
    @State private var o = BatchOptions()
    @State private var toFolder = false
    @State private var preview: NSImage?
    @State private var previewData: Data?

    private var photos: [AssetRow] { request.assetIDs.compactMap { model.assetsByID[$0] }.filter { $0.mediaType == "image" } }

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Edit \(photos.count.formatted()) Photo\(photos.count == 1 ? "" : "s")").font(.title3.bold())
                GroupBox("1 · What to change") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Auto Enhance", isOn: $o.autoEnhance)
                        Picker("Background", selection: $o.background) {
                            ForEach(BatchOptions.Background.allCases) { Text($0.rawValue).tag($0) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
                GroupBox("2 · Shape and size") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Shape", selection: $o.aspect) {
                            ForEach(EditorView.aspects, id: \.0) { name, v in Text(name).tag(v) }
                        }
                        Toggle("Keep the main subject in frame", isOn: $o.smartCrop).disabled(o.aspect == nil)
                        Picker("Size", selection: $o.size) { ForEach(BatchOptions.Size.allCases) { Text($0.label).tag($0) } }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
                GroupBox("3 · Save") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("", selection: $toFolder) {
                            Text("As new copies in the library").tag(false)
                            Text("To a folder…").tag(true)
                        }
                        .pickerStyle(.radioGroup).labelsHidden()
                        .disabled(!model.canSaveToLibrary)
                        Toggle("Remove location", isOn: $o.removeLocation)
                        Text(o.savesPNG ? "Saved as PNG to keep the see-through background." : "Saved as JPEG. Originals are never changed.")
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Edit \(photos.count.formatted()) Photo\(photos.count == 1 ? "" : "s")") { start() }
                        .keyboardShortcut(.defaultAction).disabled(photos.isEmpty)
                }
            }
            .frame(width: 360)
            VStack(spacing: 6) {
                ZStack {
                    if o.savesPNG { Checkerboard() } else { Color.black.opacity(0.85) }
                    if let preview { Image(nsImage: preview).resizable().scaledToFit() } else { ProgressView() }
                }
                .frame(width: 300, height: 300).clipShape(RoundedRectangle(cornerRadius: 8))
                Text("Preview of the first photo").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .onAppear { if !model.canSaveToLibrary { toFolder = true } }
        .task(id: o) {
            if previewData == nil, let first = photos.first {
                previewData = try? await model.mediaSource.fullImageData(for: first.localIdentifier)
            }
            guard let data = previewData else { return }
            try? await Task.sleep(for: .milliseconds(150))
            if Task.isCancelled { return }
            let opts = o, renderer = model.renderer
            let cg = await Offload.run { Self.render(data, opts, renderer) }
            if !Task.isCancelled, let cg { preview = NSImage(cgImage: cg, size: .zero) }
        }
    }

    nonisolated static func render(_ data: Data, _ o: BatchOptions, _ r: EditRenderer) -> CGImage? {
        AppModel.batchProcess(data, o, renderer: r, maxPreview: 900).flatMap { r.cgImage($0, maxDimension: 600) }
    }

    private func start() {
        var folder: URL?
        if toFolder {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
            panel.prompt = "Save Here"
            panel.message = "Choose where to save the edited photos"
            guard panel.runModal() == .OK, let u = panel.url else { return }
            folder = u
        }
        let ids = request.assetIDs, opts = o
        dismiss()
        model.importTask = Task { await model.runBatch(ids, opts, folder: folder) }
    }
}
