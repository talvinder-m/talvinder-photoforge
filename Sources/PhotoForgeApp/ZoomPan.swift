import SwiftUI
import AppKit

/// Zoom and position of a picture, shared by the picture and its − / Fit / + buttons.
/// 1 means "fit in the frame"; the picture can't be dragged out of view.
@MainActor @Observable
final class ZoomModel {
    var scale: CGFloat = 1
    var offset: CGSize = .zero
    /// Size of the frame the picture is shown in (set by `ZoomableView`).
    var size: CGSize = .zero

    static let maxScale: CGFloat = 10
    var isZoomed: Bool { scale > 1.01 }
    var percentLabel: String { isZoomed ? "\(Int((scale * 100).rounded()))%" : "Fit" }

    func reset() { scale = 1; offset = .zero }

    /// Zoom to `newScale`, keeping the point under `anchor` (in the frame, top-left origin) where it is.
    func zoom(to newScale: CGFloat, anchor p: CGPoint) {
        let s0 = scale
        let s1 = min(Self.maxScale, max(1, newScale))
        guard abs(s1 - s0) > 0.0001 else { return }
        let dx = p.x - size.width / 2, dy = p.y - size.height / 2
        offset = CGSize(width: dx - (dx - offset.width) * s1 / s0, height: dy - (dy - offset.height) * s1 / s0)
        scale = s1
        clamp()
    }

    func zoom(by factor: CGFloat, anchor: CGPoint) { zoom(to: scale * factor, anchor: anchor) }

    /// A button or key: zoom around the middle.
    func step(_ factor: CGFloat) { zoom(by: factor, anchor: CGPoint(x: size.width / 2, y: size.height / 2)) }

    func pan(_ d: CGSize) {
        guard isZoomed else { return }
        offset.width += d.width; offset.height += d.height
        clamp()
    }

    /// Double-tap with two fingers (or double-click on a mouse that has it): in and out.
    func toggle(at p: CGPoint) { if isZoomed { reset() } else { zoom(to: 2.5, anchor: p) } }

    func clamp() {
        guard scale > 1.0001 else { offset = .zero; return }
        let mx = (scale - 1) * size.width / 2, my = (scale - 1) * size.height / 2
        offset.width = min(mx, max(-mx, offset.width))
        offset.height = min(my, max(-my, offset.height))
    }
}

/// Shows `content` with pinch-to-zoom (trackpad), ⌘ + scroll, two-finger double-tap, two-finger pan when zoomed,
/// drag to pan (unless `panByDrag` is off), and small − / Fit / + buttons for a mouse.
struct ZoomableView<Content: View>: View {
    let zoom: ZoomModel
    var panByDrag = true
    var showButtons = true
    @ViewBuilder var content: () -> Content
    @State private var dragBase: CGSize?
    @State private var hovering = false

    var body: some View {
        content()
            .scaleEffect(zoom.scale)
            .offset(zoom.offset)
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { zoom.size = g.size; zoom.clamp() }
                    .onChange(of: g.size) { _, s in zoom.size = s; zoom.clamp() }
            })
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { v in
                        let base = dragBase ?? zoom.offset
                        dragBase = base
                        zoom.offset = CGSize(width: base.width + v.translation.width, height: base.height + v.translation.height)
                        zoom.clamp()
                    }
                    .onEnded { _ in dragBase = nil },
                including: panByDrag && zoom.isZoomed ? .all : .none)
            .overlay { ZoomCatcher(zoom: zoom).allowsHitTesting(false) }
            .overlay(alignment: .bottomTrailing) {
                if showButtons && (hovering || zoom.isZoomed) {
                    HStack(spacing: 2) {
                        Button { zoom.step(1 / 1.5) } label: { Image(systemName: "minus").frame(width: 22, height: 20) }
                            .disabled(!zoom.isZoomed).help("Zoom out")
                        Button { zoom.reset() } label: { Text(zoom.percentLabel).font(.caption.monospacedDigit()).frame(minWidth: 38, minHeight: 20) }
                            .disabled(!zoom.isZoomed).help("Fit the whole picture")
                        Button { zoom.step(1.5) } label: { Image(systemName: "plus").frame(width: 22, height: 20) }
                            .disabled(zoom.scale >= ZoomModel.maxScale - 0.01).help("Zoom in. On a trackpad you can also pinch.")
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.regularMaterial, in: Capsule())
                    .padding(8)
                    .transition(.opacity)
                }
            }
            .onHover { hovering = $0 }
    }
}

/// Listens for pinch, smart-zoom and scroll events over its frame. It never takes clicks:
/// everything under it keeps working exactly as before.
struct ZoomCatcher: NSViewRepresentable {
    let zoom: ZoomModel
    func makeNSView(context: Context) -> CatcherView { let v = CatcherView(); v.zoom = zoom; return v }
    func updateNSView(_ v: CatcherView, context: Context) { v.zoom = zoom }

    final class CatcherView: NSView {
        var zoom: ZoomModel?
        private var monitor: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .smartMagnify, .scrollWheel]) { [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.handle(event) ?? false }
                return consumed ? nil : event
            }
        }

        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }

        /// True when the event was used here.
        private func handle(_ e: NSEvent) -> Bool {
            guard let zoom, let win = window, e.window === win, !isHiddenOrHasHiddenAncestor else { return false }
            let p = convert(e.locationInWindow, from: nil)
            guard bounds.contains(p) else { return false }
            switch e.type {
            case .magnify:
                zoom.zoom(by: max(0.2, 1 + e.magnification), anchor: p)
                return true
            case .smartMagnify:
                zoom.toggle(at: p)
                return true
            case .scrollWheel:
                if e.modifierFlags.contains(.command) {
                    let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 6
                    zoom.zoom(by: exp(dy * 0.01), anchor: p)
                    return true
                }
                if zoom.isZoomed {
                    let k: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 8
                    zoom.pan(CGSize(width: e.scrollingDeltaX * k, height: e.scrollingDeltaY * k))
                    return true
                }
                return false
            default:
                return false
            }
        }
    }
}
