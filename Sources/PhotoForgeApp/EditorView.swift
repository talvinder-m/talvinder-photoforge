import SwiftUI
import PFCore
import AppKit
import CoreImage
import CryptoKit
import UniformTypeIdentifiers
import PFDatabase
import PFEditing
import PFVision
import PFDiffusion

// MARK: - State

struct EditSnapshot: Equatable {
    var adjustments = Adjustments()
    var crop = CropSpec(rect: [0, 0, 1, 1], angle: 0, flipH: false, flipV: false)
    /// Which pixel version the adjustments apply to (0 = the original; AI steps add new ones).
    var base = 0
    /// AI steps that produced `base`, for the record saved with the copy.
    var aiSteps: [String] = []
    /// The background was made transparent: save as PNG.
    var transparent = false
}

enum EditorTool: String, CaseIterable, Identifiable {
    case enhance = "Enhance", restore = "Restore", remove = "Remove", generate = "Fill & Extend", background = "Background", combine = "Combine", crop = "Crop"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .enhance: "wand.and.stars"
        case .restore: "photo.badge.checkmark"
        case .generate: "sparkles"
        case .combine: "person.2.crop.square.stack"
        case .remove: "eraser.line.dashed"
        case .background: "person.crop.rectangle.badge.plus"
        case .crop: "crop.rotate"
        }
    }
    var hint: String {
        switch self {
        case .enhance: "One-click improvement, plus fine controls"
        case .restore: "Old photos: fading, scratches, blurry faces, colour"
        case .generate: "Paint an area and describe what goes there; or make the photo bigger"
        case .combine: "Add a person or object from another photo"
        case .remove: "Paint over something to make it disappear"
        case .background: "Cut out the subject; new background or blur"
        case .crop: "Shape, smart placement, straighten"
        }
    }
}

/// A brush stroke for the Remove tool: points normalized to the photo (top-left origin);
/// width as a fraction of the photo's width.
struct Stroke: Equatable {
    var points: [CGPoint]
    var width: Double
}

@MainActor
@Observable
final class EditorState {
    var sourceData: Data?
    var bases: [CIImage] = []                 // [0] = original pixels
    var previewBases: [Int: CIImage] = [:]
    var preview: NSImage?
    var original: NSImage?
    var current = EditSnapshot()
    var history: [EditSnapshot] = [EditSnapshot()]
    var historyIndex = 0
    var loading = true
    var busy = false
    var error: String?
    var aspect: Double? = nil                 // nil = original
    var tool: EditorTool = .enhance

    // Remove
    var strokes: [Stroke] = []
    var activeStroke: Stroke?
    // Background
    var bgFrom: Int?                          // base the background is being replaced on
    var subjectMasks: [Int: CIImage] = [:]
    // Combine
    var combineFrom: Int?                     // base the subject is being placed on
    var combineSubject: CIImage?
    // AI work in progress
    var aiLabel: String?
    var aiProgress: Double?
    var aiTask: Task<Void, Never>?

    var canUndo: Bool { historyIndex > 0 }
    var canRedo: Bool { historyIndex < history.count - 1 }
    var isModified: Bool { current != EditSnapshot() }
    var fullBase: CIImage? { bases.indices.contains(current.base) ? bases[current.base] : bases.first }
    var hasAI: Bool { !current.aiSteps.isEmpty }

    func commit() {
        guard current != history[historyIndex] else { return }
        history = Array(history.prefix(historyIndex + 1)) + [current]
        historyIndex = history.count - 1
    }
    func undo() { guard canUndo else { return }; historyIndex -= 1; current = history[historyIndex]; bgFrom = nil; combineFrom = nil }
    func redo() { guard canRedo else { return }; historyIndex += 1; current = history[historyIndex]; bgFrom = nil; combineFrom = nil }
    func revert() { current = EditSnapshot(); aspect = nil; bgFrom = nil; combineFrom = nil; commit() }

    /// Adds a new pixel version made by an AI step and makes it current (undoable).
    func pushBase(_ img: CIImage, step: String, transparent: Bool? = nil, previewMax: CGFloat = 1800) {
        let normalized = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        bases.append(normalized)
        let i = bases.count - 1
        let s = min(1, previewMax / max(normalized.extent.width, normalized.extent.height))
        previewBases[i] = normalized.transformed(by: CGAffineTransform(scaleX: s, y: s))
        current.base = i
        current.aiSteps.append(step)
        if let transparent { current.transparent = transparent }
        commit()
    }

    func previewSource(_ i: Int? = nil) -> CIImage? { previewBases[i ?? current.base] ?? previewBases[0] }

    func stack(for asset: AssetRow, includeCrop: Bool = true) -> EditStack {
        var s = EditStack(source: SourceReference(photoKitLocalIdentifier: asset.localIdentifier,
                                                  sha256Hex: sourceData.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() },
                                                  accessedAt: .now))
        // AI steps are recorded (they're already in the base pixels, so rendering skips them).
        for step in current.aiSteps {
            let tool: AITool = step.hasPrefix("Remove") ? .objectRemoval : step.hasPrefix("Background") ? .backgroundRemoval
                : step.hasPrefix("Portrait") ? .depthBlur : step.hasPrefix("Faces") ? .faceRestore
                : step.hasPrefix("Colour") ? .colorize : step.hasPrefix("Repair") ? .restore
                : step.hasPrefix("Combine") ? .backgroundRemoval : step.hasPrefix("Fill") ? .objectRemoval
                : step.hasPrefix("Extend") ? .smartCrop : .autoEnhance
            s.push(EditLayer(operation: .aiEnhance(tool: tool, model: ModelStamp(name: step, version: "1", license: "", execution: "local"), strength: 1)))
        }
        s.push(EditLayer(operation: .adjust(current.adjustments)))
        if includeCrop { s.push(EditLayer(operation: .crop(current.crop))) }
        return s
    }
}

// MARK: - Editor

struct EditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let asset: AssetRow
    @State private var state = EditorState()
    @State private var showOriginal = false
    @State private var sideBySide = false
    @State private var keepMetadata = true
    @State private var removeGPS = true
    @State private var confirmClose = false
    @State private var moreEnhance = false
    @State private var moreSave = false
    @State private var askDownload: String?
    @State private var afterDownload: (() -> Void)?
    @FocusState private var canvasFocused: Bool
    @AppStorage("editor.showControls") private var showControls = true

    var body: some View {
        GeometryReader { geo in
            let narrow = geo.size.width < 900
            ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    canvas.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity).background(Color.black.opacity(0.88))
                    if showControls && !narrow {
                        Divider()
                        panel.frame(width: min(340, max(280, geo.size.width * 0.28)))
                    }
                }
                if showControls && narrow {
                    panel.frame(width: min(320, geo.size.width * 0.6))
                        .background(.regularMaterial).shadow(radius: 8)
                        .transition(.move(edge: .trailing))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: showControls)
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button("Close") { if state.isModified { confirmClose = true } else { dismiss() } }
                    .keyboardShortcut(.cancelAction)
            }
            ToolbarItemGroup {
                Button { state.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                    .keyboardShortcut("z", modifiers: .command).disabled(!state.canUndo || state.aiLabel != nil)
                    .help("Undo (⌘Z)")
                Button { state.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                    .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!state.canRedo || state.aiLabel != nil)
                    .help("Redo (⇧⌘Z)")
                Toggle(isOn: $showOriginal) { Label("Original", systemImage: showOriginal ? "eye.fill" : "eye") }
                    .help("Show the original (or hold Space)")
                Toggle(isOn: $sideBySide) { Label("Side by Side", systemImage: "rectangle.split.2x1") }
                    .help("Original and edited side by side")
                Button { state.revert() } label: { Label("Reset", systemImage: "arrow.counterclockwise") }
                    .disabled(!state.isModified || state.aiLabel != nil).help("Back to the original")
                Button { showControls.toggle() } label: { Label("Tools", systemImage: "sidebar.right") }
                    .help(showControls ? "Hide the tools" : "Show the tools")
                Button { Task { await saveCopy() } } label: { Label("Save as Copy", systemImage: "square.and.arrow.down.on.square") }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!state.isModified || state.busy || state.aiLabel != nil || !model.canSaveToLibrary)
                    .help("Save the edited photo as a new copy (⌘S). The original stays as it is.")
            }
        }
        .task { await load() }
        .task(id: renderKey) { await renderPreview() }
        .onChange(of: state.tool) { _, t in
            if t != .background { state.bgFrom = nil }
            if t != .combine { state.combineFrom = nil }
            state.strokes = []
        }
        .sheet(isPresented: $pickCombine) {
            AssetPickerSheet(title: "Choose a photo with the person or object to add", excluding: asset.id) { row in
                pickCombine = false
                if let row { loadCombineSubject(row) }
            }
            .environment(model)
        }
        .confirmationDialog("Discard your edits?", isPresented: $confirmClose) {
            Button("Discard Edits", role: .destructive) { state.aiTask?.cancel(); dismiss() }
            Button("Keep Editing", role: .cancel) {}
        } message: { Text("Your original photo is unchanged either way.") }
        .sheet(item: Binding(get: { askDownload.map { DownloadAsk(name: $0) } }, set: { askDownload = $0?.name })) { ask in
            ModelDownloadSheet(name: ask.name) { ok in
                askDownload = nil
                if ok { (afterDownload ?? runRemove)() }
                afterDownload = nil
            }
            .environment(model)
        }
    }

    private struct DownloadAsk: Identifiable { let name: String; var id: String { name } }

    /// Preview re-renders when the edit or the tool (crop is hidden while painting) changes.
    private struct RenderKey: Equatable { var snapshot: EditSnapshot; var wholePhoto: Bool }
    private var renderKey: RenderKey {
        RenderKey(snapshot: state.current, wholePhoto: state.tool == .remove || state.tool == .background || state.tool == .combine || state.tool == .generate)
    }

    // MARK: Canvas

    @ViewBuilder private var canvas: some View {
        if state.loading {
            ProgressView("Loading full-resolution photo…").foregroundStyle(.white)
        } else if let err = state.error {
            ContentUnavailableView("Couldn't open this photo", systemImage: "exclamationmark.triangle", description: Text(err))
        } else {
            ZStack {
                if sideBySide {
                    HStack(spacing: 2) { imageView(state.original, label: "Original"); imageView(state.preview, label: "Edited") }
                } else if showOriginal {
                    ZoomableView(zoom: zoom, panByDrag: true) { imageView(state.original, label: "Original") }
                } else {
                    let paintable = (state.tool == .remove || (state.tool == .generate && model.canGenerate)) && state.aiLabel == nil
                    // While painting, dragging paints: move around with two fingers (or scroll) instead.
                    ZoomableView(zoom: zoom, panByDrag: !paintable) { imageView(state.preview, label: nil, paintable: paintable) }
                }
                if let label = state.aiLabel { aiOverlay(label) }
            }
            .focusable()
            .focused($canvasFocused)
            .focusEffectDisabled()
            .onAppear { canvasFocused = true }
            .onKeyPress(.space, phases: [.down, .up]) { press in
                showOriginal = press.phase == .down
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "+=")) { _ in zoom.step(1.5); return .handled }
            .onKeyPress(characters: CharacterSet(charactersIn: "-_")) { _ in zoom.step(1 / 1.5); return .handled }
            .onKeyPress(characters: CharacterSet(charactersIn: "0")) { _ in zoom.reset(); return .handled }
            .onKeyPress(characters: CharacterSet(charactersIn: "[]")) { press in
                guard state.tool == .remove || state.tool == .generate else { return .ignored }
                brushSize = min(0.25, max(0.005, brushSize * (press.characters == "]" ? 1.25 : 0.8)))
                return .handled
            }
        }
    }

    @AppStorage("editor.brush") private var brushSize = 0.04
    @State private var zoom = ZoomModel()
    @AppStorage("remove.best") private var removeBest = MachineProfile.detect().isAppleSilicon
    @State private var hover: CGPoint?

    private func imageView(_ img: NSImage?, label: String?, paintable: Bool = false) -> some View {
        GeometryReader { geo in
            let box = fitRect(img?.size ?? .zero, in: geo.size.applyingInset(14))
            ZStack(alignment: .topLeading) {
                if state.current.transparent && label == nil {
                    Checkerboard().frame(width: box.width, height: box.height).offset(x: box.minX, y: box.minY)
                }
                if let img {
                    Image(nsImage: img).resizable().frame(width: box.width, height: box.height).offset(x: box.minX, y: box.minY)
                }
                if paintable {
                    strokesLayer(box: box)
                    if let h = hover {
                        Circle().strokeBorder(.white, lineWidth: 1.5).shadow(radius: 1)
                            .frame(width: brushSize * box.width, height: brushSize * box.width)
                            .position(h).allowsHitTesting(false)
                    }
                }
                if let label {
                    Text(label).font(.caption.bold()).padding(6).background(.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white).padding(16)
                }
            }
            .contentShape(Rectangle())
            .gesture(paintable ? paintGesture(box: box) : nil)
            .onContinuousHover { phase in
                if case .active(let p) = phase, paintable { hover = p } else { hover = nil }
            }
        }
    }

    private func fitRect(_ size: CGSize, in area: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let s = min(area.width / size.width, area.height / size.height)
        let w = size.width * s, h = size.height * s
        return CGRect(x: (area.width - w) / 2 + 14, y: (area.height - h) / 2 + 14, width: w, height: h)
    }

    private func strokesLayer(box: CGRect) -> some View {
        Canvas { ctx, _ in
            for s in state.strokes + (state.activeStroke.map { [$0] } ?? []) {
                var p = Path()
                for (i, pt) in s.points.enumerated() {
                    let q = CGPoint(x: box.minX + pt.x * box.width, y: box.minY + pt.y * box.height)
                    if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
                }
                if s.points.count == 1, let pt = s.points.first {
                    let q = CGPoint(x: box.minX + pt.x * box.width, y: box.minY + pt.y * box.height)
                    p.addLine(to: CGPoint(x: q.x + 0.1, y: q.y))
                }
                ctx.stroke(p, with: .color(.red.opacity(0.55)),
                           style: StrokeStyle(lineWidth: s.width * box.width, lineCap: .round, lineJoin: .round))
            }
        }
        .allowsHitTesting(false)
    }

    private func paintGesture(box: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                hover = v.location
                let pt = CGPoint(x: (v.location.x - box.minX) / box.width, y: (v.location.y - box.minY) / box.height)
                if state.activeStroke == nil { state.activeStroke = Stroke(points: [], width: brushSize) }
                state.activeStroke?.points.append(pt)
            }
            .onEnded { _ in
                if let s = state.activeStroke { state.strokes.append(s) }
                state.activeStroke = nil
                // It disappears when you lift (Remove); Fill waits for a description.
                if state.tool == .remove { runRemove() }
            }
    }

    private func aiOverlay(_ label: String) -> some View {
        VStack(spacing: 12) {
            if let p = state.aiProgress {
                ProgressView(value: p).frame(width: 220)
            } else {
                ProgressView().controlSize(.large)
            }
            Text(label).font(.headline)
            Button("Cancel") { state.aiTask?.cancel(); state.aiLabel = nil; state.aiProgress = nil; state.strokes = [] }
        }
        .padding(22)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .foregroundStyle(.primary)
    }

    // MARK: Tools panel

    private var panel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(spacing: 4) {
                    ForEach(EditorTool.allCases) { t in
                        Button { state.tool = t } label: {
                            HStack(spacing: 10) {
                                Image(systemName: t.symbol).frame(width: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(t.rawValue).font(.callout.weight(.semibold))
                                    if state.tool == t { Text(t.hint).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .background(state.tool == t ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Divider()
                Group {
                    switch state.tool {
                    case .enhance: enhancePanel
                    case .restore: restorePanel
                    case .combine: combinePanel
                    case .remove: removePanel
                    case .generate: generatePanel
                    case .background: backgroundPanel
                    case .crop: cropPanel
                    }
                }
                .disabled(state.aiLabel != nil)
                Divider()
                savePanel
            }
            .padding(16)
        }
    }

    // Enhance

    private var enhancePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { runAI("Enhancing…", step: "Auto enhance") { base, _ in SubjectTools.autoEnhance(base) } } label: {
                Label("Auto Enhance", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            Text("Improves light and colour for this photo. Press again to strengthen; ⌘Z to undo.")
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("More options", isExpanded: $moreEnhance) {
                VStack(alignment: .leading, spacing: 14) {
                    section("Light") {
                        slider("Exposure", \.adjustments.exposure, -2...2)
                        slider("Contrast", \.adjustments.contrast, -1...1)
                        slider("Highlights", \.adjustments.highlights, -1...0)
                        slider("Shadows", \.adjustments.shadows, -1...1)
                        slider("Whites", \.adjustments.whites, -1...1)
                        slider("Blacks", \.adjustments.blacks, -1...1)
                    }
                    section("Colour") {
                        slider("Temperature", \.adjustments.temperature, -1...1)
                        slider("Tint", \.adjustments.tint, -1...1)
                        slider("Vibrance", \.adjustments.vibrance, -1...1)
                        slider("Saturation", \.adjustments.saturation, -1...1)
                    }
                    section("Detail") {
                        slider("Clarity", \.adjustments.clarity, -1...1)
                        slider("Dehaze", \.adjustments.dehaze, 0...1)
                        slider("Sharpness", \.adjustments.sharpness, 0...2)
                        slider("Noise Reduction", \.adjustments.noiseReduction, 0...1)
                    }
                    section("Effects") {
                        slider("Vignette", \.adjustments.vignette, 0...1)
                        slider("Grain", \.adjustments.grain, 0...1)
                    }
                }
                .padding(.top, 8)
            }
            Button { model.upscaleRequest = asset; dismiss() } label: {
                Label("Upscale to 2K…", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .disabled(max(asset.pixelWidth, asset.pixelHeight) >= 2048)
            .help("AI upscaling of the original photo, in its own window")
        }
    }

    // Remove

    private var removeName: String { model.models.removalModel(preferBest: removeBest) }

    private var removePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Paint over anything you want to remove: a wire, a stranger, a spot. It disappears when you let go.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 2) {
                HStack { Text("Brush size").font(.callout); Spacer(); Text("[ ]").font(.caption.monospaced()).foregroundStyle(.secondary) }
                Slider(value: $brushSize, in: 0.005...0.25).controlSize(.small)
            }
            Picker("Quality", selection: $removeBest) {
                Text("Fast").tag(false)
                Text(model.machine.isAppleSilicon ? "Best" : "Best (slow on this Mac)").tag(true)
            }
            .pickerStyle(.segmented)
            modelStatus(removeName)
            Text(removeBest
                 ? (model.machine.isAppleSilicon ? "About 1–3 seconds per area on this Mac." : "About 15–30 seconds per area on this Mac.")
                 : (model.machine.isAppleSilicon ? "Under a second per area on this Mac." : "About 2–5 seconds per area on this Mac."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func modelStatus(_ name: String) -> some View {
        switch model.models.states[name] ?? .unknown {
        case .installed:
            Label("Ready", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
        case .downloading(let f):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: f)
                Text("Downloading the model… \(Int(f * 100))%").font(.caption).foregroundStyle(.secondary)
            }
        case .installing:
            Label("Installing…", systemImage: "arrow.down.circle").font(.caption)
        case .failed(let msg):
            VStack(alignment: .leading, spacing: 4) {
                Text(msg).font(.caption).foregroundStyle(.orange)
                Button("Try Again") { askDownload = name }
            }
        case .notInstalled, .unknown:
            HStack {
                Text("Needs a one-time download\(model.models.size(name).map { " (\(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)))" } ?? "").")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Download") { askDownload = name }.controlSize(.small)
            }
            .task { _ = try? await model.models.loadManifest() }
        }
    }

    private func runRemove() {
        guard !state.strokes.isEmpty, let base = state.fullBase else { return }
        let name = removeName
        guard model.models.isInstalled(name) else { askDownload = name; return }
        let strokes = state.strokes
        let ext = base.extent
        let inpainter: Inpainter
        do { inpainter = try model.inpainter(name) } catch {
            model.banner = "The removal model couldn't be loaded: \(error.localizedDescription)"
            state.strokes = []; return
        }
        runAI("Removing…", step: "Remove (\(inpainter.name))", progress: true) { _, cg in
            guard let cg else { throw Inpainter.InpaintError.badImage }
            guard let mask = Self.maskImage(strokes, width: Int(ext.width), height: Int(ext.height)) else { throw Inpainter.InpaintError.emptyMask }
            let out = try inpainter.inpaint(cg, mask: mask)
            return CIImage(cgImage: out)
        }
    }

    /// The painted strokes as a full-resolution mask (white = remove).
    nonisolated static func maskImage(_ strokes: [Stroke], width: Int, height: Int) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setStrokeColor(gray: 1, alpha: 1); ctx.setFillColor(gray: 1, alpha: 1)
        ctx.setLineCap(.round); ctx.setLineJoin(.round)
        let W = CGFloat(width), H = CGFloat(height)
        for s in strokes {
            let pts = s.points.map { CGPoint(x: $0.x * W, y: (1 - $0.y) * H) }   // bottom-left origin
            ctx.setLineWidth(CGFloat(s.width) * W)
            if pts.count == 1, let p = pts.first {
                let r = CGFloat(s.width) * W / 2
                ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
            } else if let first = pts.first {
                ctx.beginPath(); ctx.move(to: first)
                for p in pts.dropFirst() { ctx.addLine(to: p) }
                ctx.strokePath()
            }
        }
        return ctx.makeImage()
    }

    // Background

    @State private var bgChoice = "transparent"
    @State private var bgColor = Color.white
    @State private var bgBlur = 18.0
    @State private var bgEdge = 0.0
    @State private var bgPhoto: CGImage?

    private var backgroundPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if state.bgFrom == nil {
                Button { startBackground() } label: {
                    Label("Remove Background", systemImage: "person.crop.rectangle.badge.plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                Button { startBackground(blur: true) } label: { Label("Portrait Blur", systemImage: "camera.aperture").frame(maxWidth: .infinity) }
                Text("Finds the main subject (people, pets, objects) automatically.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("New background").font(.headline)
                Picker("", selection: $bgChoice) {
                    Text("None").tag("transparent")
                    Text("Colour").tag("color")
                    Text("Blur").tag("blur")
                    Text("Photo").tag("photo")
                }
                .pickerStyle(.segmented).labelsHidden()
                .onChange(of: bgChoice) { applyBackground() }
                switch bgChoice {
                case "color":
                    HStack {
                        ColorPicker("Colour", selection: $bgColor, supportsOpacity: false)
                        Spacer()
                        ForEach([Color.white, Color(white: 0.94), .black], id: \.self) { c in
                            Button { bgColor = c } label: { Circle().fill(c).overlay(Circle().stroke(.secondary)).frame(width: 18, height: 18) }
                                .buttonStyle(.plain)
                        }
                    }
                    .onChange(of: bgColor) { applyBackground() }
                case "blur":
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Strength").font(.callout)
                        Slider(value: $bgBlur, in: 4...60, onEditingChanged: { if !$0 { applyBackground() } }).controlSize(.small)
                    }
                case "photo":
                    Button(bgPhoto == nil ? "Choose a Photo…" : "Choose Another Photo…") { pickBackgroundPhoto() }
                default:
                    Text("Saved as PNG so the background stays see-through.").font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("More options") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Edge").font(.callout)
                        Slider(value: $bgEdge, in: -6...3, onEditingChanged: { if !$0 { applyBackground() } }).controlSize(.small)
                        Text("Left: softer edge · Right: tighter cut").font(.caption2).foregroundStyle(.secondary)
                    }.padding(.top, 6)
                }
                Button("Done") { state.bgFrom = nil }
            }
        }
    }

    private func startBackground(blur: Bool = false) {
        guard let base = state.fullBase else { return }
        let from = state.current.base
        state.aiLabel = "Finding the subject…"
        state.aiTask = Task {
            let renderer = model.renderer
            let found: CIImage? = await Offload.run {
                guard let cg = renderer.cgImage(base) else { return nil }
                return SubjectTools.subjectMask(cg)?.mask
            }
            state.aiLabel = nil
            guard !Task.isCancelled else { return }
            guard let found else {
                model.banner = "No clear subject was found in this photo."
                return
            }
            state.subjectMasks[from] = found
            state.bgFrom = from
            bgChoice = blur ? "blur" : "transparent"
            applyBackground()
        }
    }

    private func applyBackground() {
        guard let from = state.bgFrom, state.bases.indices.contains(from), let mask = state.subjectMasks[from] else { return }
        let src = state.bases[from]
        let bg: SubjectTools.Background
        switch bgChoice {
        case "color":
            let c = NSColor(bgColor).usingColorSpace(.sRGB) ?? .white
            bg = .color(red: c.redComponent, green: c.greenComponent, blue: c.blueComponent)
        case "blur": bg = .blur(radius: bgBlur * Double(max(src.extent.width, src.extent.height)) / 1800)
        case "photo":
            guard let p = bgPhoto else { return }
            bg = .image(p)
        default: bg = .transparent
        }
        let edge = bgEdge
        let step = bgChoice == "blur" ? "Portrait blur" : "Background (\(bgChoice))"
        runAI("Applying…", step: step, transparent: bgChoice == "transparent", from: from) { _, _ in
            SubjectTools.replaceBackground(src, mask: mask, with: bg, edge: edge)
        }
    }

    private func pickBackgroundPhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Choose a photo to use as the new background"
        guard panel.runModal() == .OK, let url = panel.url,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
        bgPhoto = cg
        applyBackground()
    }

    // Restore

    @State private var faceStrength = 0.8
    @State private var colourAmount = 1.0

    private var restorePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { runRepair() } label: { Label("Repair Old Photo", systemImage: "bandage").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
            Text("Brings back faded colour and contrast, and cleans dust, specks and fine scratches.")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Button { withModel("GFPGANFace", runFaces) } label: { Label("Sharpen Faces", systemImage: "face.smiling").frame(maxWidth: .infinity) }
            VStack(alignment: .leading, spacing: 2) {
                Text("Strength").font(.callout)
                Slider(value: $faceStrength, in: 0.3...1).controlSize(.small)
            }
            Text("Rebuilds blurry or low-resolution faces. Lower strength keeps more of the original look.")
                .font(.caption).foregroundStyle(.secondary)
            modelStatus("GFPGANFace")
            Divider()
            Button { withModel("Colorize", runColorize) } label: { Label("Colourise", systemImage: "paintpalette").frame(maxWidth: .infinity) }
            VStack(alignment: .leading, spacing: 2) {
                Text("Colour amount").font(.callout)
                Slider(value: $colourAmount, in: 0.4...2.0).controlSize(.small)
            }
            Text("Adds natural colour to black-and-white photos. Colours are the AI's best guess.")
                .font(.caption).foregroundStyle(.secondary)
            modelStatus("Colorize")
        }
    }

    /// Runs `action` now if the model is installed, otherwise after the download sheet finishes.
    private func withModel(_ name: String, _ action: @escaping () -> Void) {
        if model.models.isInstalled(name) { action() } else { afterDownload = action; askDownload = name }
    }

    private func runRepair() {
        let ctx = model.renderer.context
        runAI("Repairing…", step: "Repair") { base, _ in
            RestoreTools.denoise(RestoreTools.removeDust(RestoreTools.fixFading(base, context: ctx)), amount: 0.4)
        }
    }

    private func runFaces() {
        let restorer: FaceRestorer
        do { restorer = try model.faceRestorer() } catch { model.banner = "Face restoration couldn't start: \(error.localizedDescription)"; return }
        let ctx = model.renderer.context, strength = faceStrength
        runAI("Restoring faces…", step: "Faces restored") { base, cg in
            guard let cg else { throw Inpainter.InpaintError.badImage }
            let (out, n) = try restorer.restore(cg, strength: strength, context: ctx)
            if n == 0 { throw RestoreMessage.noFaces }
            return out
        }
    }

    private func runColorize() {
        let colorizer: Colorizer
        do { colorizer = try model.colorizer() } catch { model.banner = "Colourise couldn't start: \(error.localizedDescription)"; return }
        let ctx = model.renderer.context, amount = colourAmount
        runAI("Adding colour…", step: "Colourised") { base, _ in try colorizer.colorize(base, saturation: amount, context: ctx) }
    }

    // Fill & Extend (Stable Diffusion, Apple silicon)

    @State private var fillPrompt = ""
    @State private var seed: UInt32 = UInt32.random(in: 1...999_999)
    @State private var extendBy = 0.25

    @ViewBuilder private var generatePanel: some View {
        if !model.canGenerate {
            Text("Fill & Extend uses an image-generation AI that needs a Mac with Apple silicon (M1 or later). Everything else in the editor works on this Mac.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("Fill").font(.headline)
                Text("Paint the area, describe what should be there, then press Fill.").font(.caption).foregroundStyle(.secondary)
                TextField("e.g. a wooden bench, a small boat, blue sky", text: $fillPrompt, axis: .vertical).lineLimit(1...3)
                HStack {
                    Button { runFill(newSeed: false) } label: { Label("Fill", systemImage: "sparkles").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).disabled(state.strokes.isEmpty)
                    Button("Clear") { state.strokes = [] }.disabled(state.strokes.isEmpty)
                }
                if state.current.aiSteps.last?.hasPrefix("Fill") == true {
                    Button("Try Another Version") { state.undo(); runFill(newSeed: true) }.controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text("Brush size").font(.callout); Spacer(); Text("[ ]").font(.caption.monospaced()).foregroundStyle(.secondary) }
                    Slider(value: $brushSize, in: 0.005...0.25).controlSize(.small)
                }
                Divider()
                Text("Extend").font(.headline)
                Text("Makes the picture bigger and paints what's beyond the edges. Optional: describe it above.").font(.caption).foregroundStyle(.secondary)
                Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                    GridRow {
                        Color.clear.frame(width: 1, height: 1)
                        Button { runExtend(0, 0, extendBy, 0) } label: { Image(systemName: "arrow.up").frame(maxWidth: .infinity) }
                        Color.clear.frame(width: 1, height: 1)
                    }
                    GridRow {
                        Button { runExtend(extendBy, 0, 0, 0) } label: { Image(systemName: "arrow.left").frame(maxWidth: .infinity) }
                        Button { runExtend(extendBy / 2, extendBy / 2, extendBy / 2, extendBy / 2) } label: { Text("All").frame(maxWidth: .infinity) }
                        Button { runExtend(0, extendBy, 0, 0) } label: { Image(systemName: "arrow.right").frame(maxWidth: .infinity) }
                    }
                    GridRow {
                        Color.clear.frame(width: 1, height: 1)
                        Button { runExtend(0, 0, 0, extendBy) } label: { Image(systemName: "arrow.down").frame(maxWidth: .infinity) }
                        Color.clear.frame(width: 1, height: 1)
                    }
                }
                HStack {
                    Button("Wider") { runExtend(extendBy / 2, extendBy / 2, 0, 0) }
                    Button("Taller") { runExtend(0, 0, extendBy / 2, extendBy / 2) }
                }.controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("By \(Int(extendBy * 100))%").font(.callout)
                    Slider(value: $extendBy, in: 0.1...0.6).controlSize(.small)
                }
                modelStatus(AppModel.generatorModel)
                Text("People are never repainted, and the result is checked before it's shown. Takes about 10–40 seconds.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func withGenerator(_ action: @escaping () -> Void) {
        if model.models.isInstalled(AppModel.generatorModel) { action() } else { afterDownload = action; askDownload = AppModel.generatorModel }
    }

    private func runFill(newSeed: Bool) {
        guard !state.strokes.isEmpty, let base = state.fullBase else { return }
        withGenerator {
            let gen: ImageGenerator
            do { gen = try model.generator() } catch { model.banner = "The AI couldn't start: \(error.localizedDescription)"; return }
            if newSeed { seed &+= 7919 }
            let strokes = state.strokes, prompt = fillPrompt, s = seed, ext = base.extent
            let policy = model.policy, det = model.sensitiveDetector, ctx = model.renderer.context
            runAI("Creating…", step: "Fill: \(prompt.isEmpty ? "background" : prompt)", progress: true) { _, cg in
                guard let cg, let mask = EditorView.maskImage(strokes, width: Int(ext.width), height: Int(ext.height)) else { throw Inpainter.InpaintError.badImage }
                return try Creative.fill(cg, mask: mask, prompt: prompt, seed: s, generator: gen, detector: det, policy: policy, context: ctx) { p in
                    DispatchQueue.main.async { state.aiProgress = p }
                    return !Task.isCancelled
                }
            }
        }
    }

    private func runExtend(_ l: Double, _ r: Double, _ t: Double, _ b: Double) {
        withGenerator {
            let gen: ImageGenerator
            do { gen = try model.generator() } catch { model.banner = "The AI couldn't start: \(error.localizedDescription)"; return }
            seed &+= 7919
            let prompt = fillPrompt, s = seed, policy = model.policy, det = model.sensitiveDetector, ctx = model.renderer.context
            state.strokes = []
            runAI("Extending…", step: "Extend", progress: true) { _, cg in
                guard let cg else { throw Inpainter.InpaintError.badImage }
                return try Creative.extend(cg, left: l, right: r, top: t, bottom: b, prompt: prompt, seed: s, generator: gen,
                                           detector: det, policy: policy, context: ctx) { p in
                    DispatchQueue.main.async { state.aiProgress = p }
                    return !Task.isCancelled
                }
            }
        }
    }

    // Combine

    @State private var pickCombine = false
    @State private var placement = Compositing.Placement()

    private var combinePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { pickCombine = true } label: {
                Label(state.combineSubject == nil ? "Choose a Photo…" : "Choose Another Photo…", systemImage: "photo.on.rectangle.angled")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            Button("From a File…") { pickCombineFile() }.controlSize(.small)
            Text("The main person or object is cut out of that photo and placed into this one. Move and size it below.")
                .font(.caption).foregroundStyle(.secondary)
            if state.combineSubject != nil && state.combineFrom != nil {
                placeSlider("Size", \.height, 0.1...1.2)
                placeSlider("Left ↔ Right", \.center.x, 0...1)
                placeSlider("Up ↕ Down", \.center.y, 0...1)
                Toggle("Mirror", isOn: Binding(get: { placement.flipped }, set: { placement.flipped = $0; applyCombine() }))
                Toggle("Match the lighting", isOn: Binding(get: { placement.harmonize }, set: { placement.harmonize = $0; applyCombine() }))
                Toggle("Shadow", isOn: Binding(get: { placement.shadow }, set: { placement.shadow = $0; applyCombine() }))
                Button("Done") { state.combineFrom = nil }
            }
        }
    }

    private func placeSlider(_ label: String, _ kp: WritableKeyPath<Compositing.Placement, CGFloat>, _ range: ClosedRange<CGFloat>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.callout)
            Slider(value: Binding(get: { placement[keyPath: kp] }, set: { placement[keyPath: kp] = $0 }), in: range,
                   onEditingChanged: { if !$0 { applyCombine() } }).controlSize(.small)
        }
    }
    private func placeSlider(_ label: String, _ kp: WritableKeyPath<Compositing.Placement, Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.callout)
            Slider(value: Binding(get: { placement[keyPath: kp] }, set: { placement[keyPath: kp] = $0 }), in: range,
                   onEditingChanged: { if !$0 { applyCombine() } }).controlSize(.small)
        }
    }

    private func loadCombineSubject(_ row: AssetRow) {
        state.aiLabel = "Cutting out the subject…"
        state.aiTask = Task {
            let data = try? await model.mediaSource.fullImageData(for: row.localIdentifier)
            prepareCombine(data.flatMap(EditRenderer.image(from:)))
        }
    }

    private func pickCombineFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Choose a photo with the person or object to add"
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        state.aiLabel = "Cutting out the subject…"
        state.aiTask = Task { prepareCombine(EditRenderer.image(from: data)) }
    }

    private func prepareCombine(_ img: CIImage?) {
        let renderer = model.renderer
        state.aiLabel = "Cutting out the subject…"
        state.aiTask = Task {
            let cut: CIImage? = await Offload.run {
                guard let img, let cg = renderer.cgImage(img, maxDimension: 3000) else { return nil }
                guard let c = Compositing.cutout(cg, context: renderer.context), let px = renderer.cgImage(c) else { return nil }
                return CIImage(cgImage: px)
            }
            state.aiLabel = nil
            guard !Task.isCancelled else { return }
            guard let cut else { model.banner = "No clear person or object was found in that photo."; return }
            state.combineSubject = cut
            state.combineFrom = state.current.base
            placement = Compositing.Placement()
            applyCombine()
        }
    }

    private func applyCombine() {
        guard let from = state.combineFrom, state.bases.indices.contains(from), let subject = state.combineSubject else { return }
        let ctx = model.renderer.context, p = placement
        runAI("Placing…", step: "Combine", from: from) { base, _ in
            Compositing.place(subject, onto: base, p, context: ctx)
        }
    }

    // Crop

    @State private var smartPlace = true

    private var cropPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Shape").font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(Self.aspects, id: \.0) { name, value in
                    Button { setAspect(value) } label: {
                        Text(name).font(.caption).frame(maxWidth: .infinity).padding(.vertical, 5)
                            .background(state.aspect == value ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }
            Toggle("Keep the main subject in frame", isOn: $smartPlace)
                .help("Places the crop over what draws the eye, instead of the centre")
            slider("Straighten", \.crop.angle, -0.5...0.5)
            HStack {
                Button { state.current.crop.flipH.toggle(); state.commit() } label: { Label("Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") }
                Button { state.current.crop.flipV.toggle(); state.commit() } label: { Label("Flip Vertical", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down") }
            }.controlSize(.small)
        }
    }

    static let aspects: [(String, Double?)] = [("Original", nil), ("Square", 1), ("4:5", 4.0 / 5), ("9:16", 9.0 / 16),
                                               ("3:2", 3.0 / 2), ("4:3", 4.0 / 3), ("16:9", 16.0 / 9), ("2:1", 2)]

    private func setAspect(_ a: Double?) {
        state.aspect = a
        guard let a, let src = state.previewSource() else {
            state.current.crop.rect = [0, 0, 1, 1]; state.commit(); return
        }
        if smartPlace, let cg = model.renderer.cgImage(src, maxDimension: 800) {
            state.current.crop.rect = SubjectTools.smartCrop(cg, aspect: a)
        } else {
            let imgAspect = Double(src.extent.width / src.extent.height)
            if a > imgAspect { let h = imgAspect / a; state.current.crop.rect = [0, (1 - h) / 2, 1, h] }
            else { let w = a / imgAspect; state.current.crop.rect = [(1 - w) / 2, 0, w, 1] }
        }
        state.commit()
    }

    // Save

    private var savePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { Task { await saveCopy() } } label: {
                Label("Save as Copy", systemImage: "square.and.arrow.down.on.square").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!state.isModified || state.busy || state.aiLabel != nil || !model.canSaveToLibrary)
            Text(model.canSaveToLibrary
                 ? "Adds the edited version as a new photo (album “PhotoForge Edits”). The original is kept."
                 : "This library is opened read-only. Use Export to save your edit.")
                .font(.caption).foregroundStyle(.secondary)
            Button { Task { await exportFile() } } label: { Label("Export to File…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }
                .disabled(state.busy || state.aiLabel != nil || state.bases.isEmpty)
            DisclosureGroup("More options", isExpanded: $moreSave) {
                VStack(alignment: .leading) {
                    Toggle("Keep camera details", isOn: $keepMetadata)
                    Toggle("Remove location", isOn: $removeGPS).disabled(!keepMetadata)
                }.padding(.top, 4)
            }
            if state.busy { ProgressView().controlSize(.small) }
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            content()
        }
    }

    private func slider(_ label: String, _ kp: WritableKeyPath<EditSnapshot, Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.callout)
                Spacer()
                Text(String(format: "%+.2f", state.current[keyPath: kp])).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { state.current[keyPath: kp] }, set: { state.current[keyPath: kp] = $0 }),
                   in: range, onEditingChanged: { editing in if !editing { state.commit() } })
            .controlSize(.small)
        }
        .contextMenu { Button("Reset \(label)") { state.current[keyPath: kp] = 0; state.commit() } }
    }

    // MARK: Work

    /// Runs an AI step on the current pixels (off the main thread) and adds the result as a new,
    /// undoable version. `from` = base index to start from (default: current).
    private func runAI(_ label: String, step: String, transparent: Bool? = nil, from: Int? = nil, progress: Bool = false,
                       _ work: @escaping @Sendable (CIImage, CGImage?) throws -> CIImage) {
        let idx = from ?? state.current.base
        guard state.bases.indices.contains(idx) else { return }
        let base = state.bases[idx]
        let renderer = model.renderer
        state.aiLabel = label
        state.aiProgress = nil
        state.aiTask = Task {
            let result: Result<CIImage, Error> = await Offload.run {
                Result {
                    let cg = renderer.cgImage(base)
                    let out = try work(base, cg)
                    // Render now so later steps (and undo) don't redo the work.
                    guard let pixels = renderer.cgImage(out) else { throw Inpainter.InpaintError.badImage }
                    return CIImage(cgImage: pixels)
                }
            }
            state.aiLabel = nil
            state.strokes = []
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let img):
                if from != nil, state.current.base != idx, state.bgFrom == idx || state.combineFrom == idx {
                    // Changing a background option replaces the previous choice rather than stacking.
                    state.current.base = idx
                    if let last = state.current.aiSteps.indices.last { state.current.aiSteps.remove(at: last) }
                }
                state.pushBase(img, step: step, transparent: transparent)
            case .failure(let e):
                model.banner = "\(step) didn't work: \(e.localizedDescription)"
            }
        }
    }

    private func load() async {
        do {
            let data = try await model.mediaSource.fullImageData(for: asset.localIdentifier)
            guard let full = EditRenderer.image(from: data) else { throw CocoaError(.fileReadCorruptFile) }
            state.sourceData = data
            let norm = full.transformed(by: CGAffineTransform(translationX: -full.extent.minX, y: -full.extent.minY))
            state.bases = [norm]
            let scale = min(1, 1800 / max(norm.extent.width, norm.extent.height))
            let preview = norm.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            state.previewBases[0] = preview
            if let cg = model.renderer.cgImage(preview) { state.original = NSImage(cgImage: cg, size: .zero) }
            state.loading = false
            await renderPreview()
        } catch {
            state.error = error.localizedDescription
            state.loading = false
        }
    }

    private func renderPreview() async {
        guard let src = state.previewSource() else { return }
        // While painting or cutting out, show the whole photo (crop applies afterwards).
        let stack = state.stack(for: asset, includeCrop: !(state.tool == .remove || state.tool == .background || state.tool == .combine || state.tool == .generate))
        let renderer = model.renderer
        let cg = await Offload.run { renderer.cgImage(renderer.render(src, stack: stack)) }
        if let cg { state.preview = NSImage(cgImage: cg, size: .zero) }
    }

    private func renderFull(type: UTType) async throws -> URL {
        guard let src = state.fullBase, let data = state.sourceData else { throw CocoaError(.fileReadUnknown) }
        let stack = state.stack(for: asset)
        let renderer = model.renderer
        let meta = EditRenderer.exportMetadata(from: data, stripAll: !keepMetadata, removeGPS: removeGPS)
        let ext = type.preferredFilenameExtension ?? "jpg"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoForge-\(UUID().uuidString).\(ext)")
        try await Offload.run {
            try renderer.write(renderer.render(src, stack: stack), to: url, type: type, metadata: meta)
        }
        return url
    }

    private func saveCopy() async {
        state.busy = true
        defer { state.busy = false }
        do {
            let type: UTType = state.current.transparent ? .png : .jpeg
            let url = try await renderFull(type: type)
            defer { try? FileManager.default.removeItem(at: url) }
            let suffix = state.hasAI ? " (AI edited)" : " (edited)"
            let newID = try await model.saveDerivative(fileURL: url,
                                                       suggestedName: BatchRename.stripExtension(asset.displayName) + suffix + "." + (type.preferredFilenameExtension ?? "jpg"),
                                                       album: "PhotoForge Edits")
            let stack = state.stack(for: asset)
            let models = state.current.aiSteps.isEmpty ? nil
                : (try? String(data: JSONEncoder().encode(state.current.aiSteps), encoding: .utf8)) ?? nil
            try model.db?.saveEditProject(sourceAssetID: asset.id, name: "Edit \(Date().formatted())",
                                          stackJSON: try stack.encoded(), stackVersion: EditStack.currentVersion,
                                          containsGenerative: stack.containsGenerative, outputAssetID: newID,
                                          outputPath: nil, modelsJSON: models,
                                          sourceChecksum: state.sourceData.map { Data(SHA256.hash(data: $0)) })
            model.db?.log("edit", state.hasAI ? "Saved an AI-edited copy (\(state.current.aiSteps.joined(separator: ", "))); original unchanged"
                                              : "Saved an edited copy; original unchanged")
            model.banner = "Saved as a new photo in the “PhotoForge Edits” album. The original is unchanged."
            dismiss()
            await model.syncLibrary()
        } catch {
            model.banner = "Couldn't save the copy: \(error.localizedDescription)"
        }
    }

    private func exportFile() async {
        let panel = NSSavePanel()
        panel.allowedContentTypes = state.current.transparent ? [.png, .tiff, .heic] : [.jpeg, .heic, .png, .tiff]
        panel.nameFieldStringValue = BatchRename.stripExtension(asset.displayName) + (state.current.transparent ? ".png" : ".jpg")
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        state.busy = true
        defer { state.busy = false }
        do {
            let type = UTType(filenameExtension: dest.pathExtension) ?? .jpeg
            let tmp = try await renderFull(type: type)
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.moveItem(at: tmp, to: dest)
            model.db?.log("export", "Exported an edited photo to \(dest.lastPathComponent)\(keepMetadata ? (removeGPS ? " (location removed)" : "") : " (metadata stripped)")")
            model.banner = "Exported to \(dest.lastPathComponent)."
        } catch {
            model.banner = "Export failed: \(error.localizedDescription)"
        }
    }
}

enum RestoreMessage: LocalizedError {
    case noFaces
    var errorDescription: String? { "no faces were found that are large enough to restore" }
}

/// Grey-and-white squares behind see-through areas.
struct Checkerboard: View {
    var body: some View {
        Canvas { ctx, size in
            let s: CGFloat = 10
            for y in stride(from: 0, to: size.height, by: s) {
                for x in stride(from: 0, to: size.width, by: s) where (Int(x / s) + Int(y / s)) % 2 == 0 {
                    ctx.fill(Path(CGRect(x: x, y: y, width: s, height: s)), with: .color(Color(white: 0.8)))
                }
            }
        }
        .background(Color.white)
    }
}

/// Asks before downloading a model, then shows progress.
struct ModelDownloadSheet: View {
    @Environment(AppModel.self) private var model
    let name: String
    var done: (Bool) -> Void
    @State private var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("One-time download").font(.title3.bold())
            Text("\(ModelStore.titles[name] ?? name) needs its AI model\(model.models.size(name).map { " (\(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)))" } ?? ""). It's downloaded once from PhotoForge's GitHub page and then works offline. Your photos are never uploaded.")
                .fixedSize(horizontal: false, vertical: true)
            if name == AppModel.generatorModel {
                Text("Stable Diffusion 1.5 (Apple's Core ML version) is licensed under CreativeML OpenRAIL-M, which forbids harmful or deceptive uses. PhotoForge also checks every request and result, refuses sexual images, never repaints people, and never changes what people wear.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if case .downloading(let f) = model.models.states[name] ?? .unknown {
                ProgressView(value: f)
                Text("\(Int(f * 100))%").font(.caption).foregroundStyle(.secondary)
            } else if case .installing = model.models.states[name] ?? .unknown {
                ProgressView("Installing…")
            } else if case .failed(let msg) = model.models.states[name] ?? .unknown {
                Text(msg).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { done(false) }.keyboardShortcut(.cancelAction)
                Button(running ? "Downloading…" : "Download") {
                    running = true
                    Task {
                        let ok = (try? await model.models.ensure(name)) != nil
                        running = false
                        if ok { done(true) }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(running)
            }
        }
        .padding(20)
        .frame(width: 440)
        .task { _ = try? await model.models.loadManifest() }
    }
}


