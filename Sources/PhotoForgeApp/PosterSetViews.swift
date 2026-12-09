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

/// One poster on the sheet: a style, a headline and the picture painted for it.
struct PosterSlot: Identifiable {
    let id = UUID()
    var look: PosterLook
    var title: String
    var seedOffset: UInt64
    var rev = 0                 // changes whenever the style or the details change, so an old painting is never shown for a new choice
    var art: CGImage?
    var final: CGImage?
    var failed = false
}

@MainActor @Observable
final class PosterSetState {
    var photo: CGImage?
    var loading = true
    var working: String?
    var error: String?
    var slots: [PosterSlot] = [
        PosterSlot(look: .mural, title: PosterLook.mural.defaultTitle, seedOffset: 0),
        PosterSlot(look: .pop, title: PosterLook.pop.defaultTitle, seedOffset: 1),
        PosterSlot(look: .riso, title: PosterLook.riso.defaultTitle, seedOffset: 2),
    ]
    var side = "Breathe. Slow. Live. Free."
    var tagline = "No stress only peace"
    var signature = ""
    var seed: UInt64 = UInt64.random(in: 1...999_999)
    var nextOffset: UInt64 = 3
    var selectedID: UUID?
    var task: Task<Void, Never>?
    var textTask: Task<Void, Never>?
    var generating = false
    var pumpToken = UUID()
    var saving = false

    var selected: PosterSlot? { slots.first { $0.id == selectedID } ?? slots.first }
    func text(for slot: PosterSlot) -> PosterSetText {
        PosterSetText(title: slot.title, side: side, tagline: tagline, signature: signature)
    }
    func seed(for slot: PosterSlot) -> UInt64 { seed &+ slot.seedOffset }
    /// Changes when any text changes.
    var textKey: String { slots.map(\.title).joined(separator: "|") + "#" + side + "#" + tagline + "#" + signature }
}

struct PosterSetSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: PosterSetRequest
    @State private var state = PosterSetState()

    static let size = CGSize(width: 1280, height: 1920)
    static let maxPosters = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Poster Set").font(.title2.weight(.semibold))
                    Text("One photo, as many illustrated posters as you like. Pick a style on each card; the words are real text you can change.")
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
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(state.slots) { slot in card(slot) }
                        if state.slots.count < Self.maxPosters { addTile }
                    }
                    .padding(.vertical, 4)
                }
                if let w = state.working {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text(w).font(.callout).foregroundStyle(.secondary) }
                }
                textFields
                HStack(spacing: 10) {
                    Button { rerollAll() } label: { Label("New variation", systemImage: "dice") }
                        .help("Paint every poster again with different details")
                    addMenu
                    Spacer()
                    Menu {
                        Button("Save video to library") { Task { await animate(.video, toLibrary: true) } }
                        Button("Export MP4…") { Task { await animate(.video, toLibrary: false) } }
                        Button("Export GIF…") { Task { await animate(.gif, toLibrary: false) } }
                    } label: { Label("Animated version", systemImage: "play.rectangle") }
                        .help("The photo turns into the selected poster, which then moves a little. Cartoon Character, City Pop and Cyber Neon bounce and sway.")
                        .disabled(state.selected?.final == nil || state.saving)
                    Button { exportPDF() } label: { Label("PDF (editable text)…", systemImage: "doc.text") }
                        .disabled(state.selected?.art == nil)
                    Button { Task { await save(all: false) } } label: { Label("Save this one", systemImage: "square.and.arrow.down") }
                        .disabled(state.selected?.final == nil || state.saving)
                    Button { Task { await save(all: true) } } label: { Label("Save all", systemImage: "square.and.arrow.down.on.square") }
                        .buttonStyle(.borderedProminent)
                        .disabled(!state.slots.contains { $0.final != nil } || state.saving)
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

    private func lookMenuItems(_ pick: @escaping (PosterLook) -> Void) -> some View {
        Group {
            Section("Classic") {
                ForEach(PosterLook.allCases.filter { !$0.isExtra }) { look in Button(look.rawValue) { pick(look) } }
            }
            Section("More styles") {
                ForEach(PosterLook.allCases.filter { $0.isExtra }) { look in Button(look.rawValue) { pick(look) } }
            }
        }
    }

    private var addMenu: some View {
        Menu {
            lookMenuItems { addSlot($0) }
        } label: { Label("Add poster", systemImage: "plus.rectangle.on.rectangle") }
            .disabled(state.slots.count >= Self.maxPosters)
            .help("Add another poster in any style")
    }

    private var addTile: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "plus.circle").font(.system(size: 34)).foregroundStyle(.secondary)
            Text("Add a poster").font(.headline)
            Text("Comic Pop Art, City Pop, Cyber Neon, Riso Multi-Exposure, Anime End Screen, Riso Indie, Cartoon Character…")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            addMenu.labelStyle(.titleOnly)
            Spacer()
        }
        .padding(12)
        .frame(width: 210, height: 420)
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
    }

    private func card(_ slot: PosterSlot) -> some View {
        let selected = state.selected?.id == slot.id
        return VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12))
                if let cg = slot.final {
                    Image(nsImage: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
                        .resizable().aspectRatio(contentMode: .fit)
                } else if slot.failed {
                    Text("Couldn't paint this one.\nTry another style or photo.").font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
                } else {
                    ProgressView()
                }
            }
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay { RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: selected ? 3 : 1) }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 4) {
                    Button { reroll(slot.id) } label: { Image(systemName: "dice") }
                        .help("Paint this one again with different details")
                    if state.slots.count > 1 {
                        Button { removeSlot(slot.id) } label: { Image(systemName: "xmark") }
                            .help("Remove this poster")
                    }
                }
                .buttonStyle(.borderless).labelStyle(.iconOnly)
                .padding(5)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                .padding(6)
            }
            .contentShape(Rectangle())
            .onTapGesture { state.selectedID = slot.id }
            Menu {
                lookMenuItems { changeLook(slot.id, to: $0) }
            } label: { Text(slot.look.rawValue).font(.headline) }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Change the style of this poster")
            Text(slot.look.blurb).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(3, reservesSpace: true)
            TextField("Title", text: Binding(get: { state.slots.first { $0.id == slot.id }?.title ?? "" },
                                             set: { v in if let i = state.slots.firstIndex(where: { $0.id == slot.id }) { state.slots[i].title = v } }))
                .textFieldStyle(.roundedBorder)
        }
        .frame(width: 270)
    }

    private var textFields: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            GridRow {
                Text("Side words").foregroundStyle(.secondary)
                TextField("Breathe. Slow. Live. Free.", text: Binding(get: { state.side }, set: { state.side = $0 })).textFieldStyle(.roundedBorder)
                    .help("A few short words used as a slogan, caption or credit line (it depends on the style)")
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
        state.selectedID = state.slots.first?.id
        pump()
    }

    /// Paints every poster that has no painting yet, one after another. Safe to call again at any time.
    private func pump() {
        guard let photo = state.photo, !state.generating else { return }
        state.generating = true
        let token = UUID()
        state.pumpToken = token
        let ctx = model.renderer.context, size = Self.size
        state.task = Task {
            defer { if state.pumpToken == token { state.generating = false; state.working = nil } }
            while !Task.isCancelled {
                guard let slot = state.slots.first(where: { $0.art == nil && !$0.failed }) else { break }
                let pending = state.slots.filter { $0.art == nil && !$0.failed }.count
                state.working = "Painting “\(slot.look.rawValue)”… (\(pending) to go)"
                let text = state.text(for: slot)
                let look = slot.look, seed = state.seed(for: slot), rev = slot.rev
                let out: (CGImage, CGImage)? = await Offload.run {
                    guard let a = PosterSet.art(photo, look: look, size: size, seed: seed, context: ctx),
                          let f = PosterSet.compose(art: a, look: look, text: text, size: size, seed: seed) else { return nil }
                    return (a, f)
                }
                if Task.isCancelled { return }
                guard let i = state.slots.firstIndex(where: { $0.id == slot.id }) else { continue }       // removed meanwhile
                if state.slots[i].rev != rev { continue }                                                  // changed meanwhile: paint it again
                if let out { state.slots[i].art = out.0; state.slots[i].final = out.1 } else { state.slots[i].failed = true }
            }
        }
    }

    private func restart() {
        state.task?.cancel()
        state.generating = false
        state.pumpToken = UUID()
        pump()
    }

    private func addSlot(_ look: PosterLook) {
        guard state.slots.count < Self.maxPosters else { return }
        let slot = PosterSlot(look: look, title: look.defaultTitle, seedOffset: state.nextOffset)
        state.nextOffset &+= 1
        state.slots.append(slot)
        state.selectedID = slot.id
        pump()
    }

    private func removeSlot(_ id: UUID) {
        guard state.slots.count > 1 else { return }
        state.slots.removeAll { $0.id == id }
        if state.selectedID == id { state.selectedID = state.slots.first?.id }
    }

    private func changeLook(_ id: UUID, to look: PosterLook) {
        guard let i = state.slots.firstIndex(where: { $0.id == id }), state.slots[i].look != look else { return }
        let old = state.slots[i].look
        if state.slots[i].title.isEmpty || state.slots[i].title == old.defaultTitle { state.slots[i].title = look.defaultTitle }
        state.slots[i].look = look
        state.slots[i].rev += 1
        state.slots[i].art = nil; state.slots[i].final = nil; state.slots[i].failed = false
        pump()
    }

    private func reroll(_ id: UUID) {
        guard let i = state.slots.firstIndex(where: { $0.id == id }) else { return }
        state.slots[i].seedOffset = state.nextOffset &* 7919 &+ state.slots[i].seedOffset
        state.nextOffset &+= 1
        state.slots[i].rev += 1
        state.slots[i].art = nil; state.slots[i].final = nil; state.slots[i].failed = false
        pump()
    }

    private func rerollAll() {
        state.seed &+= 7919
        for i in state.slots.indices {
            state.slots[i].rev += 1
            state.slots[i].art = nil; state.slots[i].final = nil; state.slots[i].failed = false
        }
        restart()
    }

    /// Words changed: draw the text again on the saved paintings (fast), after a short pause.
    private func scheduleRecompose() {
        state.textTask?.cancel()
        let size = Self.size
        state.textTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            for slot in state.slots {
                guard let art = slot.art else { continue }
                let text = state.text(for: slot)
                let look = slot.look, seed = state.seed(for: slot), id = slot.id, rev = slot.rev
                let f: CGImage? = await Offload.run { PosterSet.compose(art: art, look: look, text: text, size: size, seed: seed) }
                if Task.isCancelled { return }
                if let f, let i = state.slots.firstIndex(where: { $0.id == id }), state.slots[i].rev == rev { state.slots[i].final = f }
            }
        }
    }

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
        let chosen: [PosterSlot] = all ? state.slots.filter { $0.final != nil } : (state.selected.map { [$0] } ?? [])
        state.saving = true
        defer { state.saving = false }
        var saved = 0
        for (n, slot) in chosen.enumerated() {
            guard let cg = slot.final, let data = jpegData(cg) else { continue }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoForge-\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: tmp) }
            do {
                try data.write(to: tmp)
                let number = chosen.count > 1 ? " \(n + 1)" : ""
                _ = try await model.saveDerivative(fileURL: tmp, suggestedName: "Poster\(number) \(slot.look.rawValue) \(stamp()) (AI edited).jpg", album: "PhotoForge Creations")
                saved += 1
            } catch { model.banner = "Couldn't save: \(error.localizedDescription)"; return }
        }
        model.db?.log("create", "Made \(saved) poster\(saved == 1 ? "" : "s") from one photo; original unchanged")
        model.banner = saved == 1 ? "Saved the poster in the “PhotoForge Creations” album." : "Saved \(saved) posters in the “PhotoForge Creations” album."
        await model.syncLibrary()
        if all { dismiss() }
    }

    private func exportPDF() {
        guard let slot = state.selected, let art = slot.art else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = (slot.title.isEmpty ? "Poster" : slot.title) + ".pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if PosterSet.pdf(art: art, look: slot.look, text: state.text(for: slot), size: Self.size, seed: state.seed(for: slot), to: url) {
            model.banner = "Exported \(url.lastPathComponent). The words stay editable text in Preview, Pages or Illustrator."
        } else { model.banner = "Couldn't write the PDF." }
    }

    /// The photo turning into the poster, then the poster "boiling" (or, for the character looks, bobbing) like hand-drawn animation.
    private func animate(_ format: MotionWriter.Format, toLibrary: Bool) async {
        guard let slot = state.selected, let photo = state.photo, let poster = slot.final else { return }
        let look = slot.look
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
        let seed = state.seed(for: slot)
        let width = format == .gif ? 540 : 720
        let lively = look.lively
        let r: Result<Void, Error> = await Offload.run {
            Result {
                let frames = PosterSet.animationFrames(photo: photo, poster: poster, width: width, frameCount: lively ? 72 : 60, seed: seed, lively: lively)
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
