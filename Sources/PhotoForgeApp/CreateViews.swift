import SwiftUI
import AppKit
import CoreImage
import UniformTypeIdentifiers
import PFCore
import PFDatabase
import PFEditing
import PFVision

/// Pick one photo from the open library.
struct AssetPickerSheet: View {
    @Environment(AppModel.self) private var model
    let title: String
    var excluding: Int64? = nil
    var done: (AssetRow?) -> Void
    @State private var chosen: AssetRow?

    var body: some View {
        let rows = model.assets.filter { !$0.isVideo && $0.id != excluding && !model.sensitiveIDs.contains($0.id) }
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 4)], spacing: 4) {
                    ForEach(rows) { r in
                        AssetThumbnail(localIdentifier: r.localIdentifier, side: 192)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay { if chosen?.id == r.id { RoundedRectangle(cornerRadius: 3).stroke(Color.accentColor, lineWidth: 4) } }
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { done(r) }
                            .onTapGesture { chosen = r }
                    }
                }
            }
            HStack {
                Text("\(rows.count) photos").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { done(nil) }.keyboardShortcut(.cancelAction)
                Button("Choose") { done(chosen) }.keyboardShortcut(.defaultAction).disabled(chosen == nil)
            }
        }
        .padding(16)
        .frame(width: 720, height: 560)
    }
}

// MARK: - Create from several photos

enum CreateKind: String, CaseIterable, Identifiable {
    case collage = "Collage", panorama = "Panorama", hdr = "HDR", groupShot = "Best Group Shot"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .collage: "rectangle.3.group"
        case .panorama: "pano"
        case .hdr: "camera.aperture"
        case .groupShot: "person.3"
        }
    }
    var hint: String {
        switch self {
        case .collage: "Arrange photos in a layout, with a caption"
        case .panorama: "Stitch overlapping shots into one wide photo"
        case .hdr: "Blend shots taken at different brightness"
        case .groupShot: "Everyone's best face from a burst of group photos"
        }
    }
    var minCount: Int { self == .collage ? 2 : 2 }
    var maxCount: Int { self == .collage ? 12 : (self == .panorama ? 12 : 8) }
}

struct CreateRequest: Identifiable, Equatable {
    var id = UUID()
    var kind: CreateKind
    var assetIDs: [Int64]
}

/// Menu of things to make from the selected photos.
struct CreateMenu: View {
    @Environment(AppModel.self) private var model
    let ids: [Int64]
    var body: some View {
        Menu {
            ForEach(CreateKind.allCases) { k in
                Button { model.createRequest = CreateRequest(kind: k, assetIDs: ids) } label: { Label(k.rawValue, systemImage: k.symbol) }
                    .disabled(ids.count < k.minCount)
            }
            Divider()
            Button { model.animateRequest = AnimateRequest(kind: .motion, assetIDs: Array(ids.prefix(1))) } label: { Label("3D Motion", systemImage: "cube.transparent") }
            Button { model.animateRequest = AnimateRequest(kind: .living, assetIDs: Array(ids.prefix(1))) } label: { Label("Living Photo", systemImage: "water.waves") }
            Button { model.animateRequest = AnimateRequest(kind: .morph, assetIDs: ids) } label: { Label("Morph", systemImage: "arrow.triangle.merge") }
                .disabled(ids.count < 2)
        } label: { Label("Create", systemImage: "sparkles.rectangle.stack") }
        .help("Make something new from the selected photos: collage, panorama, HDR, best group shot, morph")
    }
}

@MainActor @Observable
final class CreateState {
    var kind: CreateKind
    var photos: [CGImage] = []
    var loading = true
    var working: String?
    var result: CGImage?
    var error: String?
    var collage = CollageStyle()
    var task: Task<Void, Never>?
    init(kind: CreateKind) { self.kind = kind }
}

struct CreateSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: CreateRequest
    @State private var state: CreateState
    @State private var bg = Color.white
    @State private var captionColor = Color(white: 0.1)

    init(request: CreateRequest) {
        self.request = request
        _state = State(initialValue: CreateState(kind: request.kind))
    }

    static let sizes: [(String, CGSize)] = [("Square", CGSize(width: 2048, height: 2048)), ("Portrait 4:5", CGSize(width: 2048, height: 2560)),
                                            ("Story 9:16", CGSize(width: 1440, height: 2560)), ("Wide 16:9", CGSize(width: 2560, height: 1440)),
                                            ("A4 print", CGSize(width: 2480, height: 3508))]

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black.opacity(0.85)
                if let r = state.result {
                    Image(nsImage: NSImage(cgImage: r, size: .zero)).resizable().aspectRatio(contentMode: .fit).padding(12)
                } else if let e = state.error {
                    ContentUnavailableView("Couldn't make it", systemImage: "exclamationmark.triangle", description: Text(e)).foregroundStyle(.white)
                }
                if state.loading || state.working != nil {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.large)
                        Text(state.working ?? "Loading photos…").foregroundStyle(.white)
                    }
                    .padding(20).background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            controls.frame(width: 300)
        }
        .frame(minWidth: 900, minHeight: 600)
        .task { await load() }
        .onDisappear { state.task?.cancel() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Make", selection: Binding(get: { state.kind }, set: { state.kind = $0; run() })) {
                ForEach(CreateKind.allCases) { k in Label(k.rawValue, systemImage: k.symbol).tag(k) }
            }
            Text(state.kind.hint).font(.caption).foregroundStyle(.secondary)
            Text("\(request.assetIDs.count) photos").font(.caption).foregroundStyle(.secondary)
            Divider()
            if state.kind == .collage { collageControls }
            if state.kind == .groupShot {
                Text("Take the photos from the same spot. PhotoForge lines them up and picks each person's best face (eyes open, looking good).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if state.kind == .panorama {
                Text("Use photos that overlap by about a third, taken from left to right or in any order.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if state.kind == .hdr {
                Text("Use 2–5 shots of the same scene at different brightness, from a steady position.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { Task { await save() } } label: { Label("Save as New Photo", systemImage: "square.and.arrow.down.on.square").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(state.result == nil || state.working != nil || !model.canSaveToLibrary)
            Button { export() } label: { Label("Export to File…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }
                .disabled(state.result == nil || state.working != nil)
            Text("Your original photos are not changed.").font(.caption2).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(16)
    }

    @ViewBuilder private var collageControls: some View {
        let layouts = Collage.layouts(for: state.photos.count)
        VStack(alignment: .leading, spacing: 10) {
            Text("Layout").font(.subheadline.weight(.semibold))
            HStack(spacing: 6) {
                ForEach(layouts.indices, id: \.self) { i in
                    Button { state.collage.layout = i; run() } label: { LayoutIcon(cells: layouts[i]).frame(width: 40, height: 50) }
                        .buttonStyle(.plain)
                        .padding(3)
                        .background(state.collage.layout == i ? Color.accentColor.opacity(0.3) : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
            }
            Picker("Size", selection: Binding(get: { Self.sizes.firstIndex { $0.1 == state.collage.size } ?? 1 },
                                              set: { state.collage.size = Self.sizes[$0].1; run() })) {
                ForEach(Self.sizes.indices, id: \.self) { i in Text(Self.sizes[i].0).tag(i) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Spacing").font(.callout)
                Slider(value: Binding(get: { state.collage.spacing }, set: { state.collage.spacing = $0 }), in: 0...0.05,
                       onEditingChanged: { if !$0 { run() } }).controlSize(.small)
                Text("Rounded corners").font(.callout)
                Slider(value: Binding(get: { state.collage.cornerRadius }, set: { state.collage.cornerRadius = $0 }), in: 0...0.2,
                       onEditingChanged: { if !$0 { run() } }).controlSize(.small)
            }
            ColorPicker("Background", selection: $bg, supportsOpacity: false)
                .onChange(of: bg) { _, c in state.collage.background = Self.rgb(c); run() }
            TextField("Caption (optional)", text: Binding(get: { state.collage.caption }, set: { state.collage.caption = $0 }))
                .onSubmit { run() }
            if !state.collage.caption.isEmpty {
                HStack {
                    Toggle("At the top", isOn: Binding(get: { state.collage.captionAtTop }, set: { state.collage.captionAtTop = $0; run() }))
                    ColorPicker("", selection: $captionColor, supportsOpacity: false).labelsHidden()
                        .onChange(of: captionColor) { _, c in state.collage.captionColor = Self.rgb(c); run() }
                }
                Button("Update Caption") { run() }.controlSize(.small)
            }
        }
    }

    static func rgb(_ c: Color) -> SIMD3<Double> {
        let n = NSColor(c).usingColorSpace(.sRGB) ?? .white
        return SIMD3(n.redComponent, n.greenComponent, n.blueComponent)
    }

    private func load() async {
        let rows = request.assetIDs.compactMap { id in model.assets.first { $0.id == id } }.filter { !$0.isVideo }
        let renderer = model.renderer
        var out: [CGImage] = []
        for r in rows {
            guard let data = try? await model.mediaSource.fullImageData(for: r.localIdentifier) else { continue }
            let cg: CGImage? = await Offload.run { EditRenderer.image(from: data).flatMap { renderer.cgImage($0, maxDimension: 4096) } }
            if let cg { out.append(cg) }
        }
        state.photos = out
        state.loading = false
        if out.count < 2 && state.kind != .collage { state.error = "Choose at least two photos." } else { run() }
    }

    private func run() {
        guard !state.photos.isEmpty else { return }
        state.task?.cancel()
        let photos = state.photos, kind = state.kind, style = state.collage, ctx = model.renderer.context
        let renderer = model.renderer
        state.working = kind == .collage ? "Arranging…" : kind == .panorama ? "Stitching…" : kind == .hdr ? "Blending…" : "Finding the best faces…"
        state.error = nil
        state.task = Task {
            let r: Result<CGImage, Error> = await Offload.run {
                Result {
                    switch kind {
                    case .collage:
                        guard let c = Collage.render(photos, style: style) else { throw CocoaError(.fileWriteUnknown) }
                        return c
                    case .panorama:
                        guard let c = renderer.cgImage(try MergeTools.panorama(photos)) else { throw CocoaError(.fileWriteUnknown) }
                        return c
                    case .hdr:
                        guard let c = renderer.cgImage(try MergeTools.fuseExposures(photos, context: ctx)) else { throw CocoaError(.fileWriteUnknown) }
                        return c
                    case .groupShot:
                        let g = try MergeTools.analyseGroup(photos)
                        guard let c = renderer.cgImage(MergeTools.composeGroup(g.aligned, faces: g.faces, reference: g.reference)) else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        return c
                    }
                }
            }
            guard !Task.isCancelled else { return }
            state.working = nil
            switch r {
            case .success(let img): state.result = img
            case .failure(let e): state.result = nil; state.error = e.localizedDescription
            }
        }
    }

    private func writeResult(to url: URL, type: UTType) throws {
        guard let r = state.result, let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, r, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }

    private func save() async {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoForge-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try writeResult(to: tmp, type: .jpeg)
            let name = "\(state.kind.rawValue) \(Date().formatted(date: .abbreviated, time: .shortened)) (AI edited).jpg"
                .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
            _ = try await model.saveDerivative(fileURL: tmp, suggestedName: name, album: "PhotoForge Creations")
            model.db?.log("create", "Made a \(state.kind.rawValue.lowercased()) from \(state.photos.count) photos; originals unchanged")
            model.banner = "Saved in the “PhotoForge Creations” album."
            dismiss()
            await model.syncLibrary()
        } catch {
            model.banner = "Couldn't save: \(error.localizedDescription)"
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.jpeg, .png, .heic, .tiff]
        panel.nameFieldStringValue = "\(state.kind.rawValue).jpg"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try writeResult(to: url, type: UTType(filenameExtension: url.pathExtension) ?? .jpeg)
            model.banner = "Exported to \(url.lastPathComponent)."
        } catch { model.banner = "Export failed: \(error.localizedDescription)" }
    }
}

/// Small picture of a collage layout.
struct LayoutIcon: View {
    let cells: [CGRect]
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                ForEach(cells.indices, id: \.self) { i in
                    let r = cells[i]
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.secondary.opacity(0.55))
                        .frame(width: max(1, r.width * g.size.width - 2), height: max(1, r.height * g.size.height - 2))
                        .offset(x: r.minX * g.size.width + 1, y: r.minY * g.size.height + 1)
                }
            }
        }
    }
}
