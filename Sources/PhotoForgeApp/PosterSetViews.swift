import SwiftUI
import AppKit
import CoreImage
import UniformTypeIdentifiers
import PFCore
import PFEditing
import PFVision

/// Ask for the Poster Set sheet for one photo.
struct PosterSetRequest: Identifiable, Equatable {
    var id = UUID()
    var assetID: Int64
}

@MainActor @Observable
final class PosterSetState {
    var photo: CGImage?
    var loading = true
    var working: String?
    var error: String?
    var arts: [PosterLook: CGImage] = [:]
    var finals: [PosterLook: CGImage] = [:]
    var titles: [PosterLook: String] = [.mural: "REST.", .pop: "DREAM FREE", .riso: "SLOW DOWN"]
    var side = "Breathe. Slow. Live. Free."
    var tagline = "No stress only peace"
    var signature = ""
    var seed: UInt64 = UInt64.random(in: 1...999_999)
    var selected: PosterLook = .mural
    var task: Task<Void, Never>?
    var textTask: Task<Void, Never>?
    var saving = false

    func text(for look: PosterLook) -> PosterSetText {
        PosterSetText(title: titles[look] ?? "", side: side, tagline: tagline, signature: signature)
    }
    /// Changes when any text changes.
    var textKey: String { PosterLook.allCases.map { titles[$0] ?? "" }.joined(separator: "|") + "#" + side + "#" + tagline + "#" + signature }
}

struct PosterSetSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: PosterSetRequest
    @State private var state = PosterSetState()

    static let size = CGSize(width: 1280, height: 1920)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Poster Set").font(.title2.weight(.semibold))
                    Text("One photo, three illustrated posters. The words are real text: change them any time.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") { state.task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
            }

            if state.loading {
                VStack { ProgressView("Opening the photo…") }.frame(maxWidth: .infinity, minHeight: 420)
            } else if let e = state.error {
                Text(e).foregroundStyle(.red).frame(maxWidth: .infinity, minHeight: 200)
            } else {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(PosterLook.allCases) { look in card(look) }
                }
                if let w = state.working {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text(w).font(.callout).foregroundStyle(.secondary) }
                }
                textFields
                HStack(spacing: 10) {
                    Button { reroll() } label: { Label("New variation", systemImage: "dice") }
                        .help("Paint all three again with different details")
                        .disabled(state.working != nil)
                    Spacer()
                    Menu {
                        Button("Save video to library") { Task { await animate(.video, toLibrary: true) } }
                        Button("Export MP4…") { Task { await animate(.video, toLibrary: false) } }
                        Button("Export GIF…") { Task { await animate(.gif, toLibrary: false) } }
                    } label: { Label("Animated version of \(state.selected.rawValue)", systemImage: "play.rectangle") }
                        .disabled(state.finals[state.selected] == nil || state.saving)
                    Button { exportPDF() } label: { Label("PDF (editable text)…", systemImage: "doc.text") }
                        .disabled(state.arts[state.selected] == nil)
                    Button { Task { await save(all: false) } } label: { Label("Save this one", systemImage: "square.and.arrow.down") }
                        .disabled(state.finals[state.selected] == nil || state.saving)
                    Button { Task { await save(all: true) } } label: { Label("Save all three", systemImage: "square.and.arrow.down.on.square") }
                        .buttonStyle(.borderedProminent)
                        .disabled(state.finals.count < PosterLook.allCases.count || state.saving)
                }
                Text("Your original photo is never changed. Posters are saved as new copies in the “PhotoForge Creations” album.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(minWidth: 940, idealWidth: 980, minHeight: 760)
        .task { await load() }
        .onChange(of: state.textKey) { _, _ in scheduleRecompose() }
        .onDisappear { state.task?.cancel(); state.textTask?.cancel() }
    }

    // MARK: Pieces

    private func card(_ look: PosterLook) -> some View {
        let selected = state.selected == look
        return VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12))
                if let cg = state.finals[look] {
                    Image(nsImage: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
                        .resizable().aspectRatio(contentMode: .fit)
                } else {
                    ProgressView()
                }
            }
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay { RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: selected ? 3 : 1) }
            .contentShape(Rectangle())
            .onTapGesture { state.selected = look }
            Text(look.rawValue).font(.headline)
            Text(look.blurb).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(2, reservesSpace: true)
            TextField("Title", text: Binding(get: { state.titles[look] ?? "" }, set: { state.titles[look] = $0 }))
                .textFieldStyle(.roundedBorder)
        }
        .frame(maxWidth: .infinity)
    }

    private var textFields: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            GridRow {
                Text("Side words").foregroundStyle(.secondary)
                TextField("Breathe. Slow. Live. Free.", text: Binding(get: { state.side }, set: { state.side = $0 })).textFieldStyle(.roundedBorder)
                    .help("A few short words that stack up next to the figure")
            }
            GridRow {
                Text("Tagline").foregroundStyle(.secondary)
                TextField("No stress only peace", text: Binding(get: { state.tagline }, set: { state.tagline = $0 })).textFieldStyle(.roundedBorder)
            }
            GridRow {
                Text("Signature").foregroundStyle(.secondary)
                TextField("Optional", text: Binding(get: { state.signature }, set: { state.signature = $0 })).textFieldStyle(.roundedBorder)
            }
        }
    }

    // MARK: Work

    private func load() async {
        guard let row = model.assets.first(where: { $0.id == request.assetID }), !row.isVideo else {
            state.loading = false; state.error = "Choose a photo."; return
        }
        if model.sensitiveIDs.contains(row.id) { state.loading = false; state.error = "This photo is in the private review, so it can't be used here."; return }
        let renderer = model.renderer
        guard let data = try? await model.mediaSource.fullImageData(for: row.localIdentifier) else {
            state.loading = false; state.error = "Couldn't open that photo."; return
        }
        let cg: CGImage? = await Offload.run { EditRenderer.image(from: data).flatMap { renderer.cgImage($0, maxDimension: 3000) } }
        guard let cg else { state.loading = false; state.error = "Couldn't read that photo."; return }
        state.photo = cg
        state.loading = false
        generateAll()
    }

    private func generateAll() {
        guard let photo = state.photo else { return }
        state.task?.cancel()
        let seed = state.seed, ctx = model.renderer.context, size = Self.size
        let texts = Dictionary(uniqueKeysWithValues: PosterLook.allCases.map { ($0, state.text(for: $0)) })
        state.working = "Painting…"
        state.task = Task {
            for (n, look) in PosterLook.allCases.enumerated() {
                if Task.isCancelled { return }
                state.working = "Painting “\(look.rawValue)” (\(n + 1) of \(PosterLook.allCases.count))…"
                let text = texts[look] ?? PosterSetText()
                let out: (CGImage, CGImage)? = await Offload.run {
                    guard let a = PosterSet.art(photo, look: look, size: size, seed: seed &+ UInt64(n), context: ctx),
                          let f = PosterSet.compose(art: a, look: look, text: text, size: size, seed: seed &+ UInt64(n)) else { return nil }
                    return (a, f)
                }
                if Task.isCancelled { return }
                if let out { state.arts[look] = out.0; state.finals[look] = out.1 }
                else { state.error = "Couldn't paint the “\(look.rawValue)” poster."; break }
            }
            state.working = nil
        }
    }

    private func reroll() {
        state.seed &+= 7919
        state.arts = [:]; state.finals = [:]
        generateAll()
    }

    /// Words changed: draw the text again on the saved paintings (fast), after a short pause.
    private func scheduleRecompose() {
        state.textTask?.cancel()
        let seed = state.seed, size = Self.size
        state.textTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            for (n, look) in PosterLook.allCases.enumerated() {
                guard let art = state.arts[look] else { continue }
                let text = state.text(for: look)
                let f: CGImage? = await Offload.run { PosterSet.compose(art: art, look: look, text: text, size: size, seed: seed &+ UInt64(n)) }
                if Task.isCancelled { return }
                if let f { state.finals[look] = f }
            }
        }
    }

    private func seedFor(_ look: PosterLook) -> UInt64 { state.seed &+ UInt64(PosterLook.allCases.firstIndex(of: look) ?? 0) }

    private func jpegData(_ cg: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.93] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    private func stamp() -> String {
        Date().formatted(date: .abbreviated, time: .shortened).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
    }

    private func save(all: Bool) async {
        let looks = all ? PosterLook.allCases : [state.selected]
        state.saving = true
        defer { state.saving = false }
        var saved = 0
        for look in looks {
            guard let cg = state.finals[look], let data = jpegData(cg) else { continue }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoForge-\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: tmp) }
            do {
                try data.write(to: tmp)
                _ = try await model.saveDerivative(fileURL: tmp, suggestedName: "Poster \(look.rawValue) \(stamp()) (AI edited).jpg", album: "PhotoForge Creations")
                saved += 1
            } catch { model.banner = "Couldn't save: \(error.localizedDescription)"; return }
        }
        model.db?.log("create", "Made \(saved) poster\(saved == 1 ? "" : "s") from one photo; original unchanged")
        model.banner = saved == 1 ? "Saved the poster in the “PhotoForge Creations” album." : "Saved \(saved) posters in the “PhotoForge Creations” album."
        await model.syncLibrary()
        if all { dismiss() }
    }

    private func exportPDF() {
        let look = state.selected
        guard let art = state.arts[look] else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = ((state.titles[look] ?? "").isEmpty ? "Poster" : state.titles[look]!) + ".pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if PosterSet.pdf(art: art, look: look, text: state.text(for: look), size: Self.size, seed: seedFor(look), to: url) {
            model.banner = "Exported \(url.lastPathComponent). The words stay editable text in Preview, Pages or Illustrator."
        } else { model.banner = "Couldn't write the PDF." }
    }

    /// The photo turning into the poster, then the poster "boiling" like hand-drawn animation.
    private func animate(_ format: MotionWriter.Format, toLibrary: Bool) async {
        let look = state.selected
        guard let photo = state.photo, let poster = state.finals[look] else { return }
        let dest: URL
        let name = "Poster \(look.rawValue) \(stamp())"
        if toLibrary {
            dest = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoForge-\(UUID().uuidString).mp4")
        } else {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [format == .gif ? .gif : .mpeg4Movie]
            panel.nameFieldStringValue = name + (format == .gif ? ".gif" : ".mp4")
            guard panel.runModal() == .OK, let u = panel.url else { return }
            dest = u
        }
        state.saving = true
        state.working = format == .gif ? "Making the GIF…" : "Making the video…"
        defer { state.saving = false; state.working = nil }
        let seed = seedFor(look)
        let width = format == .gif ? 540 : 720
        let r: Result<Void, Error> = await Offload.run {
            Result {
                let frames = PosterSet.animationFrames(photo: photo, poster: poster, width: width, frameCount: 60, seed: seed)
                guard let first = frames.first else { throw CocoaError(.fileWriteUnknown) }
                let w = try MotionWriter(url: dest, format: format, width: first.width, height: first.height, fps: 12, frameCount: frames.count, gifMaxSide: 720)
                for f in frames { try w.add(f) }
                try w.finish()
            }
        }
        do {
            try r.get()
            if toLibrary {
                defer { try? FileManager.default.removeItem(at: dest) }
                _ = try await model.saveDerivative(fileURL: dest, suggestedName: name + " (AI edited).mp4", album: "PhotoForge Creations")
                model.db?.log("create", "Made an animated poster video; original unchanged")
                model.banner = "Saved the video in the “PhotoForge Creations” album."
                await model.syncLibrary()
            } else {
                model.banner = "Exported \(dest.lastPathComponent)."
            }
        } catch { model.banner = "Couldn't make the animation: \(error.localizedDescription)" }
    }
}
