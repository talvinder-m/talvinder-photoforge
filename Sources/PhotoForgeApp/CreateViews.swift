import SwiftUI
import AppKit
import CoreImage
import UniformTypeIdentifiers
import PFCore
import PFDatabase
import PFEditing
import PFVision
import PFDiffusion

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
    case collage = "Collage", panorama = "Panorama", hdr = "HDR", groupShot = "Best Group Shot",
         compose = "Compose with AI", poster = "Poster / Wallpaper"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .collage: "rectangle.3.group"
        case .panorama: "pano"
        case .hdr: "camera.aperture"
        case .groupShot: "person.3"
        case .compose: "square.stack.3d.up"
        case .poster: "doc.richtext"
        }
    }
    var hint: String {
        switch self {
        case .collage: "Arrange photos in a layout, with a caption"
        case .panorama: "Stitch overlapping shots into one wide photo"
        case .hdr: "Blend shots taken at different brightness"
        case .groupShot: "Everyone's best face from a burst of group photos"
        case .compose: "One picture from several: the people and things from your photos, together in one scene"
        case .poster: "A poster or wallpaper from a photo, with your own text"
        }
    }
    var minCount: Int { self == .poster ? 1 : 2 }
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
    var poster = PosterStyle()
    var aiStyle = "None"
    var styled: CGImage?                  // poster photo after an AI style
    var composeBackground = 0
    var composePrompt = ""
    var composeBlend = 0.35
    var seed: UInt32 = UInt32.random(in: 1...999_999)
    var progress: Double?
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
                        if let p = state.progress { ProgressView(value: p).frame(width: 220) } else { ProgressView().controlSize(.large) }
                        Text(state.working ?? "Loading photos…").foregroundStyle(.white)
                        if state.progress != nil { Button("Stop") { state.task?.cancel(); state.working = nil; state.progress = nil }.controlSize(.small) }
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
        .sheet(isPresented: $askSD) {
            ModelDownloadSheet(name: AppModel.generatorModel) { ok in
                askSD = false
                if ok, let f = afterSD, let g = try? model.generator() { f(g) }
                afterSD = nil
            }
            .environment(model)
        }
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
            if state.kind == .poster { posterControls }
            if state.kind == .compose { composeControls }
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
            if state.kind == .poster {
                Button { exportPDF() } label: { Label("Export PDF (editable text)…", systemImage: "doc.text").frame(maxWidth: .infinity) }
                    .disabled(state.result == nil || state.working != nil)
                Button { setWallpaper() } label: { Label("Set as Desktop Wallpaper", systemImage: "menubar.dock.rectangle").frame(maxWidth: .infinity) }
                    .disabled(state.result == nil || state.working != nil)
            }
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
        if out.count < state.kind.minCount { state.error = "Choose at least \(state.kind.minCount) photos." } else {
            if state.kind == .compose || state.composePrompt.isEmpty { describeForCompose() }
            run()
        }
    }

    private func run() {
        guard !state.photos.isEmpty else { return }
        state.task?.cancel()
        let photos = state.photos, kind = state.kind, style = state.collage, ctx = model.renderer.context
        let renderer = model.renderer
        let poster = state.poster, styled = state.styled
        if kind == .compose { runCompose(ai: false); return }
        state.working = kind == .collage || kind == .poster ? "Arranging…" : kind == .panorama ? "Stitching…" : kind == .hdr ? "Blending…" : "Finding the best faces…"
        state.progress = nil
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
                    case .poster:
                        let base = styled ?? photos[0]
                        let looked = Poster.applyLook(CIImage(cgImage: base), poster.look, enhance: poster.enhance && styled == nil)
                        guard let lookedCG = renderer.cgImage(looked), let c = Poster.render(lookedCG, style: poster) else { throw CocoaError(.fileWriteUnknown) }
                        return c
                    case .compose:
                        throw CocoaError(.featureUnsupported)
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

    // MARK: Poster

    static let posterSizes: [(String, CGSize)] = {
        var list: [(String, CGSize)] = [("Poster A4 (print)", CGSize(width: 2480, height: 3508)), ("Poster A3 (print)", CGSize(width: 3508, height: 4961)),
                                        ("Instagram post", CGSize(width: 1080, height: 1350)), ("Instagram story", CGSize(width: 1080, height: 1920)),
                                        ("iPhone wallpaper", CGSize(width: 1290, height: 2796))]
        if let s = NSScreen.main {
            let px = CGSize(width: s.frame.width * s.backingScaleFactor, height: s.frame.height * s.backingScaleFactor)
            list.append(("This Mac's wallpaper (\(Int(px.width))×\(Int(px.height)))", px))
        }
        list.append(("Mac wallpaper 5K", CGSize(width: 5120, height: 2880)))
        return list
    }()
    static let aiStyles: [(String, String)] = [("None", ""), ("Oil Painting", "an oil painting, expressive brush strokes, rich colours"),
                                               ("Watercolour", "a delicate watercolour painting, soft washes, paper texture"),
                                               ("Pencil Sketch", "a detailed pencil sketch, graphite shading"),
                                               ("Cinematic", "cinematic film still, dramatic lighting, teal and orange grade, 35mm"),
                                               ("Fantasy", "fantasy concept art, magical atmosphere, glowing light"),
                                               ("Vintage Postcard", "a vintage travel postcard, retro print, muted colours"),
                                               ("Pop Art", "bold pop art print, halftone dots, bright flat colours")]

    @ViewBuilder private var posterControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Size", selection: Binding(get: { Self.posterSizes.firstIndex { $0.1 == state.poster.size } ?? 0 },
                                              set: { state.poster.size = Self.posterSizes[$0].1; run() })) {
                ForEach(Self.posterSizes.indices, id: \.self) { i in Text(Self.posterSizes[i].0).tag(i) }
            }
            Picker("Layout", selection: Binding(get: { state.poster.template }, set: { state.poster.template = $0; run() })) {
                ForEach(PosterStyle.Template.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Look", selection: Binding(get: { state.poster.look }, set: { state.poster.look = $0; run() })) {
                ForEach(PosterStyle.Look.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Lettering", selection: Binding(get: { state.poster.font }, set: { state.poster.font = $0; run() })) {
                ForEach(PosterStyle.Font.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            TextField("Title", text: Binding(get: { state.poster.title }, set: { state.poster.title = $0 })).onSubmit { run() }
            TextField("Subtitle", text: Binding(get: { state.poster.subtitle }, set: { state.poster.subtitle = $0 })).onSubmit { run() }
            TextField("Small print (date, place…)", text: Binding(get: { state.poster.footer }, set: { state.poster.footer = $0 })).onSubmit { run() }
            Button("Update Text") { run() }.controlSize(.small)
            Divider()
            Text("Creative style (AI)").font(.subheadline.weight(.semibold))
            if model.canGenerate {
                Picker("Style", selection: Binding(get: { state.aiStyle }, set: { state.aiStyle = $0 })) {
                    ForEach(Self.aiStyles, id: \.0) { Text($0.0).tag($0.0) }
                }
                .labelsHidden()
                HStack {
                    Button(state.styled == nil ? "Apply Style" : "Try Again") { applyAIStyle() }
                        .disabled(state.aiStyle == "None" || state.working != nil)
                    if state.styled != nil { Button("Remove Style") { state.styled = nil; run() }.controlSize(.small) }
                }
                Text("Repaints the photo in that style; people stay as they are.").font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("AI styles need a Mac with Apple silicon. The looks above work on every Mac.").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func applyAIStyle() {
        guard let prompt = Self.aiStyles.first(where: { $0.0 == state.aiStyle })?.1, !prompt.isEmpty, let photo = state.photos.first else { return }
        withGenerator { gen in
            state.seed &+= 7919
            let seed = state.seed, policy = model.policy, det = model.sensitiveDetector, ctx = model.renderer.context, renderer = model.renderer
            runAI("Painting in the \(state.aiStyle.lowercased()) style…") { progress in
                let out = try Creative.restyle(photo, prompt: prompt, strength: 0.55, keepPeople: true, seed: seed, generator: gen,
                                               detector: det, policy: policy, context: ctx, progress: progress)
                guard let cg = renderer.cgImage(out) else { throw ImageGenerator.GenError.badInput }
                return cg
            } done: { img in state.styled = img; run() }
        }
    }

    // MARK: Compose

    @ViewBuilder private var composeControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Background").font(.subheadline.weight(.semibold))
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(state.photos.indices, id: \.self) { i in
                        Image(nsImage: NSImage(cgImage: state.photos[i], size: .zero)).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: 54, height: 54).clipped()
                            .overlay { if state.composeBackground == i { RoundedRectangle(cornerRadius: 3).stroke(Color.accentColor, lineWidth: 3) } }
                            .onTapGesture { state.composeBackground = i; runCompose(ai: false) }
                    }
                }
            }
            Text("The main person or thing from each of the other photos is placed into it.").font(.caption).foregroundStyle(.secondary)
            if model.canGenerate {
                Divider()
                Text("Blend with AI").font(.subheadline.weight(.semibold))
                TextField("What the picture shows", text: Binding(get: { state.composePrompt }, set: { state.composePrompt = $0 }), axis: .vertical)
                    .lineLimit(2...4)
                Text("Filled in from what PhotoForge sees in your photos. Change it if you like.").font(.caption2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("How much the AI may rework the scene").font(.callout)
                    Slider(value: Binding(get: { state.composeBlend }, set: { state.composeBlend = $0 }), in: 0.15...0.7).controlSize(.small)
                }
                Button(state.result == nil ? "Blend" : "Blend (try another)") { runCompose(ai: true) }
                    .buttonStyle(.borderedProminent).disabled(state.working != nil)
                Text("The people and things you added are kept exactly as they are; the AI makes the scene around them fit.")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("AI blending needs a Mac with Apple silicon; the placement, lighting match and shadows work on every Mac.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func describeForCompose() {
        let photos = state.photos
        Task {
            let text: String = await Offload.run { Creative.describe(photos) }
            if state.composePrompt.isEmpty { state.composePrompt = text }
        }
    }

    private func runCompose(ai: Bool) {
        let photos = state.photos, bgIdx = state.composeBackground, prompt = state.composePrompt
        let blend = Float(state.composeBlend), ctx = model.renderer.context, renderer = model.renderer
        let policy = model.policy, det = model.sensitiveDetector
        let go: (ImageGenerator?) -> Void = { gen in
            if ai { state.seed &+= 7919 }
            let seed = state.seed
            runAI(ai ? "Blending into one picture…" : "Placing…") { progress in
                let out = try Creative.compose(photos, background: bgIdx, prompt: prompt, blend: ai ? blend : 0, seed: seed, generator: gen,
                                               detector: det, policy: policy, context: ctx, progress: progress)
                guard let cg = renderer.cgImage(out) else { throw ImageGenerator.GenError.badInput }
                return cg
            } done: { img in state.result = img }
        }
        if ai { withGenerator { go($0) } } else { go(nil) }
    }

    // MARK: AI plumbing

    @State private var askSD = false
    @State private var afterSD: ((ImageGenerator) -> Void)?

    /// Loads the generator (downloading the model the first time), then runs `body`.
    private func withGenerator(_ body: @escaping (ImageGenerator) -> Void) {
        guard model.canGenerate else { return }
        guard model.models.isInstalled(AppModel.generatorModel) else { afterSD = body; askSD = true; return }
        do { body(try model.generator()) } catch { state.error = "The AI couldn't start: \(error.localizedDescription)" }
    }

    private func runAI(_ label: String, _ work: @escaping @Sendable ((Double) -> Bool) throws -> CGImage, done: @escaping (CGImage) -> Void) {
        state.task?.cancel()
        state.working = label
        state.progress = 0
        state.error = nil
        state.task = Task {
            final class Flag: @unchecked Sendable { var stop = false }
            let flag = Flag()
            let r: Result<CGImage, Error> = await withTaskCancellationHandler {
                await Offload.run {
                    Result {
                        try work { p in
                            DispatchQueue.main.async { if state.working != nil { state.progress = p } }
                            return !flag.stop
                        }
                    }
                }
            } onCancel: { flag.stop = true }
            guard !Task.isCancelled else { return }
            state.working = nil; state.progress = nil
            switch r {
            case .success(let img): done(img)
            case .failure(let e): state.error = e.localizedDescription
            }
        }
    }

    private func exportPDF() {
        guard let photo = state.styled ?? state.photos.first else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = (state.poster.title.isEmpty ? "Poster" : state.poster.title) + ".pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let looked = Poster.applyLook(CIImage(cgImage: photo), state.poster.look, enhance: state.poster.enhance && state.styled == nil)
        guard let cg = model.renderer.cgImage(looked), Poster.pdf(cg, style: state.poster, to: url) else { model.banner = "Couldn't write the PDF."; return }
        model.banner = "Exported \(url.lastPathComponent). The text stays editable in Preview, Pages or Illustrator."
    }

    private func setWallpaper() {
        let dir = AppModel.supportDir.appendingPathComponent("Wallpapers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("PhotoForge-\(Int(Date().timeIntervalSince1970)).jpg")
        do {
            try writeResult(to: url, type: .jpeg)
            for screen in NSScreen.screens {
                try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [.imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                                                                                     .allowClipping: true])
            }
            model.banner = "Set as your desktop picture."
        } catch { model.banner = "Couldn't set the wallpaper: \(error.localizedDescription)" }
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
