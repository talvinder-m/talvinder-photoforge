import SwiftUI
import AppKit
import CoreImage
import UniformTypeIdentifiers
import PFCore
import PFDatabase
import PFEditing
import PFVision

enum AnimateKind: String, CaseIterable, Identifiable {
    case motion = "3D Motion", living = "Living Photo", morph = "Morph"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .motion: "cube.transparent"
        case .living: "water.waves"
        case .morph: "arrow.triangle.merge"
        }
    }
    var hint: String {
        switch self {
        case .motion: "The camera glides and near things move more than far ones"
        case .living: "Paint what should move (water, sky, hair); the rest stays still"
        case .morph: "One photo smoothly turns into the next"
        }
    }
}

struct AnimateRequest: Identifiable, Equatable {
    var id = UUID()
    var kind: AnimateKind
    var assetIDs: [Int64]
}

@MainActor @Observable
final class AnimateState {
    var kind: AnimateKind
    var photos: [CGImage] = []
    var depth: FloatMap?
    var frames: [CGImage] = []
    var working: String?
    var progress: Double?
    var error: String?
    var task: Task<Void, Never>?
    // Options
    var motion: Animator.Motion = .orbit
    var amount = 0.6
    var seconds = 4.0
    var strokes: [Stroke] = []
    var direction = 0.0
    var speed = 0.5
    var brush = 0.06
    init(kind: AnimateKind) { self.kind = kind }
}

struct AnimateSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: AnimateRequest
    @State private var state: AnimateState
    @State private var askDownload = false
    @State private var active: Stroke?
    static let previewSide = 540
    static let outputSide = 1080
    static let fps = 30

    init(request: AnimateRequest) {
        self.request = request
        _state = State(initialValue: AnimateState(kind: request.kind))
    }

    var body: some View {
        HStack(spacing: 0) {
            stage.frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity).background(Color.black.opacity(0.88))
            Divider()
            controls.frame(width: 300)
        }
        .frame(minWidth: 900, minHeight: 600)
        .task { await load() }
        .onDisappear { state.task?.cancel() }
        .sheet(isPresented: $askDownload) {
            ModelDownloadSheet(name: "DepthAnything") { ok in askDownload = false; if ok { Task { await prepareDepth() } } }
                .environment(model)
        }
    }

    // MARK: Stage

    @ViewBuilder private var stage: some View {
        ZStack {
            if state.kind == .living && state.frames.isEmpty, let first = state.photos.first {
                paintable(first)
            } else if !state.frames.isEmpty {
                TimelineView(.animation(minimumInterval: 1.0 / Double(Self.fps))) { tl in
                    let n = state.frames.count
                    let i = Int(tl.date.timeIntervalSinceReferenceDate * Double(Self.fps)) % max(1, n)
                    Image(nsImage: NSImage(cgImage: state.frames[min(i, n - 1)], size: .zero)).resizable().aspectRatio(contentMode: .fit)
                }
                .padding(12)
            } else if let e = state.error {
                ContentUnavailableView("Couldn't animate", systemImage: "exclamationmark.triangle", description: Text(e)).foregroundStyle(.white)
            }
            if let w = state.working {
                VStack(spacing: 10) {
                    if let p = state.progress { ProgressView(value: p).frame(width: 200) } else { ProgressView().controlSize(.large) }
                    Text(w).foregroundStyle(.white)
                    Button("Stop") { state.task?.cancel(); state.working = nil }.controlSize(.small)
                }
                .padding(20).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    /// Living Photo: paint the moving area on the first photo.
    private func paintable(_ img: CGImage) -> some View {
        GeometryReader { geo in
            let a = CGFloat(img.width) / CGFloat(img.height)
            let fit = geo.size.width / geo.size.height > a
                ? CGSize(width: geo.size.height * a, height: geo.size.height) : CGSize(width: geo.size.width, height: geo.size.width / a)
            let fitted = fit.applyingInset(12)
            ZStack {
                Image(nsImage: NSImage(cgImage: img, size: .zero)).resizable().frame(width: fitted.width, height: fitted.height)
                Canvas { ctx, size in
                    for s in state.strokes + (active.map { [$0] } ?? []) {
                        var path = Path()
                        let pts = s.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
                        if let f = pts.first { path.move(to: f); pts.dropFirst().forEach { path.addLine(to: $0) }; if pts.count == 1 { path.addLine(to: f) } }
                        ctx.stroke(path, with: .color(.cyan.opacity(0.45)), style: StrokeStyle(lineWidth: s.width * size.width, lineCap: .round, lineJoin: .round))
                    }
                }
                .frame(width: fitted.width, height: fitted.height)
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    let p = CGPoint(x: v.location.x / fitted.width, y: v.location.y / fitted.height)
                    if active == nil { active = Stroke(points: [p], width: state.brush) } else { active?.points.append(p) }
                }.onEnded { _ in if let s = active { state.strokes.append(s) }; active = nil })
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Make", selection: Binding(get: { state.kind }, set: { state.kind = $0; state.frames = []; startPreview() })) {
                ForEach(AnimateKind.allCases) { k in
                    Label(k.rawValue, systemImage: k.symbol).tag(k)
                }
            }
            Text(state.kind.hint).font(.caption).foregroundStyle(.secondary)
            Divider()
            switch state.kind {
            case .motion:
                Picker("Movement", selection: Binding(get: { state.motion }, set: { state.motion = $0; startPreview() })) {
                    ForEach(Animator.Motion.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                labelled("Strength") { Slider(value: Binding(get: { state.amount }, set: { state.amount = $0 }), in: 0.2...1, onEditingChanged: { if !$0 { startPreview() } }) }
                if !model.models.isInstalled("DepthAnything") {
                    Text("Needs a one-time download of the depth model\(model.models.size("DepthAnything").map { " (\(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)))" } ?? "").")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            case .living:
                if state.frames.isEmpty {
                    Text("Paint over the parts that should move.").font(.callout)
                    labelled("Brush size") { Slider(value: Binding(get: { state.brush }, set: { state.brush = $0 }), in: 0.02...0.2) }
                } else {
                    Button("Paint Again") { state.frames = [] }.controlSize(.small)
                }
                Text("Direction").font(.callout)
                DirectionPad(direction: Binding(get: { state.direction }, set: { state.direction = $0; if !state.frames.isEmpty { startPreview() } }))
                labelled("Speed") { Slider(value: Binding(get: { state.speed }, set: { state.speed = $0 }), in: 0.15...1, onEditingChanged: { if !$0 && !state.frames.isEmpty { startPreview() } }) }
                HStack {
                    Button("Clear") { state.strokes = []; state.frames = [] }.disabled(state.strokes.isEmpty)
                    Button("Preview") { startPreview() }.buttonStyle(.borderedProminent).disabled(state.strokes.isEmpty)
                }
            case .morph:
                if state.photos.count < 2 {
                    Text("Select two or more photos in the library, then choose Animate ▸ Morph.").font(.caption).foregroundStyle(.orange)
                } else {
                    Text("\(state.photos.count) photos, in the order selected. Faces morph best when they're the same size and position.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            labelled("Length: \(Int(state.seconds)) s") {
                Slider(value: Binding(get: { state.seconds }, set: { state.seconds = $0 }), in: 2...10, step: 1, onEditingChanged: { if !$0 { startPreview() } })
            }
            Spacer()
            Button { Task { await saveVideo(toLibrary: true) } } label: { Label("Save Video to Library", systemImage: "square.and.arrow.down.on.square").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(state.frames.isEmpty || state.working != nil || !model.canSaveToLibrary)
            HStack {
                Button { Task { await saveVideo(toLibrary: false) } } label: { Text("Export Video…").frame(maxWidth: .infinity) }
                Button { Task { await saveGIF() } } label: { Text("Export GIF…").frame(maxWidth: .infinity) }
            }
            .disabled(state.frames.isEmpty || state.working != nil)
            Text("Your original photos are not changed.").font(.caption2).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Close") { state.task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(16)
    }

    private func labelled<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 2) { Text(title).font(.callout); c().controlSize(.small) }
    }

    // MARK: Work

    private func load() async {
        let rows = request.assetIDs.compactMap { id in model.assets.first { $0.id == id } }.filter { !$0.isVideo }
        let renderer = model.renderer
        state.working = "Loading…"
        var out: [CGImage] = []
        for r in rows.prefix(12) {
            guard let data = try? await model.mediaSource.fullImageData(for: r.localIdentifier) else { continue }
            let cg: CGImage? = await Offload.run { EditRenderer.image(from: data).flatMap { renderer.cgImage($0, maxDimension: CGFloat(Self.outputSide)) } }
            if let cg { out.append(cg) }
        }
        state.photos = out
        state.working = nil
        if out.isEmpty { state.error = "No photos could be opened."; return }
        startPreview()
    }

    private func prepareDepth() async {
        guard state.depth == nil, let first = state.photos.first else { startPreview(); return }
        guard model.models.isInstalled("DepthAnything") else { askDownload = true; return }
        state.working = "Working out what's near and far…"
        state.progress = nil
        let est: DepthEstimator
        do { est = try model.depthEstimator() } catch { state.working = nil; state.error = error.localizedDescription; return }
        let d: Result<FloatMap, Error> = await Offload.run { Result { try est.depth(first) } }
        state.working = nil
        switch d {
        case .success(let m): state.depth = m; startPreview()
        case .failure(let e): state.error = e.localizedDescription
        }
    }

    private var frameCount: Int { Int(state.seconds * Double(Self.fps)) }

    private func startPreview() {
        guard !state.photos.isEmpty else { return }
        if state.kind == .motion && state.depth == nil { Task { await prepareDepth() }; return }
        if state.kind == .living && state.strokes.isEmpty { state.frames = []; return }
        if state.kind == .morph && state.photos.count < 2 { state.frames = []; return }
        state.task?.cancel()
        state.error = nil
        state.working = "Making the preview…"
        state.progress = 0
        let job = makeJob(maxSide: Self.previewSide, frames: max(24, frameCount / 2))
        state.task = Task {
            let total = Double(job.total)
            final class Collect: @unchecked Sendable { var frames: [CGImage] = [] }
            let box = Collect()
            let ok: Bool = await Offload.run {
                (try? job.run { _, img in
                    box.frames.append(img)
                    let p = Double(box.frames.count) / total
                    DispatchQueue.main.async { if state.working != nil { state.progress = p } }
                    return !Task.isCancelled
                }) != nil
            }
            guard !Task.isCancelled else { return }
            state.working = nil; state.progress = nil
            if ok && !box.frames.isEmpty {
                // Preview plays at half the frame count, so each frame is shown twice.
                state.frames = box.frames.flatMap { [$0, $0] }
            } else { state.error = "The animation couldn't be made from these photos." }
        }
    }

    /// Everything needed to make the frames off the main thread.
    struct Job: @unchecked Sendable {
        var total: Int
        var run: ((Int, CGImage) -> Bool) throws -> Void
    }

    private func makeJob(maxSide: Int, frames: Int) -> Job {
        let photos = state.photos, depth = state.depth, motion = state.motion, amount = state.amount
        let strokes = state.strokes, direction = state.direction, speed = state.speed
        switch state.kind {
        case .motion:
            return Job(total: frames) { emit in
                guard let first = photos.first, let depth else { return }
                let (w, h) = Animator.frameSize(first.width, first.height, maxSide: maxSide)
                guard let px = Pixels(first, width: w, height: h) else { return }
                Animator.parallax(px, depth: depth, motion: motion, amount: amount, frames: frames, frame: emit)
            }
        case .living:
            return Job(total: frames) { emit in
                guard let first = photos.first else { return }
                let (w, h) = Animator.frameSize(first.width, first.height, maxSide: maxSide)
                guard let px = Pixels(first, width: w, height: h), let m = EditorView.maskImage(strokes, width: w, height: h),
                      let mp = Pixels(m) else { return }
                let mask = FloatMap(width: w, height: h, v: stride(from: 0, to: mp.data.count, by: 4).map { Float(mp.data[$0]) / 255 })
                Animator.cinemagraph(px, mask: mask, direction: direction, speed: speed, frames: frames, frame: emit)
            }
        case .morph:
            let per = max(12, frames / max(1, photos.count - 1))
            return Job(total: per * max(1, photos.count - 1)) { emit in
                guard let first = photos.first else { return }
                let (w, h) = Animator.frameSize(first.width, first.height, maxSide: maxSide)
                var n = 0, keepGoing = true
                for i in 0..<(photos.count - 1) where keepGoing {
                    guard let a = Pixels(photos[i], width: w, height: h), let b = Pixels(photos[i + 1], width: w, height: h) else { continue }
                    try Animator.morph(a, b, frames: per) { _, img in
                        keepGoing = emit(n, img); n += 1
                        return keepGoing
                    }
                }
            }
        }
    }

    private func render(to url: URL, format: MotionWriter.Format) async throws {
        guard let first = state.photos.first else { return }
        let (w, h) = Animator.frameSize(first.width, first.height, maxSide: Self.outputSide)
        let job = makeJob(maxSide: Self.outputSide, frames: format == .gif ? frameCount / 2 : frameCount)
        let fps = format == .gif ? Self.fps / 2 : Self.fps
        state.working = format == .gif ? "Making the GIF…" : "Making the video…"
        state.progress = 0
        defer { state.working = nil; state.progress = nil }
        let total = Double(job.total)
        let r: Result<Void, Error> = await Offload.run {
            Result {
                let writer = try MotionWriter(url: url, format: format, width: w, height: h, fps: fps, frameCount: job.total)
                var err: Error?
                try job.run { i, img in
                    do { try writer.add(img) } catch { err = error; return false }
                    let p = Double(i + 1) / total
                    DispatchQueue.main.async { state.progress = p }
                    return true
                }
                if let err { throw err }
                try writer.finish()
            }
        }
        try r.get()
    }

    private var baseName: String {
        "\(state.kind.rawValue) \(Date().formatted(date: .abbreviated, time: .shortened))"
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
    }

    private func saveVideo(toLibrary: Bool) async {
        var dest: URL
        if toLibrary {
            dest = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoForge-\(UUID().uuidString).mp4")
        } else {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.mpeg4Movie]
            panel.nameFieldStringValue = baseName + ".mp4"
            guard panel.runModal() == .OK, let u = panel.url else { return }
            dest = u
        }
        do {
            try await render(to: dest, format: .video)
            if toLibrary {
                defer { try? FileManager.default.removeItem(at: dest) }
                _ = try await model.saveDerivative(fileURL: dest, suggestedName: baseName + " (AI edited).mp4", album: "PhotoForge Creations")
                model.db?.log("create", "Made a \(state.kind.rawValue.lowercased()) video; originals unchanged")
                model.banner = "Saved the video in the “PhotoForge Creations” album."
                await model.syncLibrary()
            } else {
                model.banner = "Exported \(dest.lastPathComponent)."
            }
        } catch {
            model.banner = "Couldn't save the video: \(error.localizedDescription)"
        }
    }

    private func saveGIF() async {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        panel.nameFieldStringValue = baseName + ".gif"
        guard panel.runModal() == .OK, let u = panel.url else { return }
        do { try await render(to: u, format: .gif); model.banner = "Exported \(u.lastPathComponent)." }
        catch { model.banner = "Couldn't make the GIF: \(error.localizedDescription)" }
    }
}

/// Eight arrows for the flow direction.
struct DirectionPad: View {
    @Binding var direction: Double
    var body: some View {
        let dirs: [(String, Double)] = [("arrow.up.left", -3 * .pi / 4), ("arrow.up", -.pi / 2), ("arrow.up.right", -.pi / 4),
                                        ("arrow.left", .pi), ("", 0), ("arrow.right", 0),
                                        ("arrow.down.left", 3 * .pi / 4), ("arrow.down", .pi / 2), ("arrow.down.right", .pi / 4)]
        Grid(horizontalSpacing: 4, verticalSpacing: 4) {
            ForEach(0..<3, id: \.self) { r in
                GridRow {
                    ForEach(0..<3, id: \.self) { c in
                        let d = dirs[r * 3 + c]
                        if d.0.isEmpty { Color.clear.frame(width: 30, height: 26) } else {
                            Button { direction = d.1 } label: { Image(systemName: d.0).frame(width: 30, height: 26) }
                                .buttonStyle(.plain)
                                .background(abs(direction - d.1) < 0.01 ? Color.accentColor.opacity(0.35) : Color.secondary.opacity(0.12),
                                            in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
            }
        }
    }
}

extension CGSize {
    func applyingInset(_ d: CGFloat) -> CGSize { CGSize(width: max(1, width - 2 * d), height: max(1, height - 2 * d)) }
}
