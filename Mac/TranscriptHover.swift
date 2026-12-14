import AppKit
import SwiftUI

/// A transcript has one exposed pointer region, independent of its message count.
@MainActor @Observable
final class TranscriptHoverRegion {
    fileprivate(set) var containsPointer = false
    fileprivate(set) var frameInWindow = NSRect.zero
    @ObservationIgnored fileprivate weak var view: TranscriptViewportView?
    private(set) var scrolling = false
    @ObservationIgnored private var idleAt = ContinuousClock.now
    @ObservationIgnored var didStopScrolling: (() -> Void)?
    @ObservationIgnored var pointerChanged: ((NSPoint?) -> Void)?

    // Wheel scrolling and direct clip-view updates don't always change the SwiftUI
    // scroll phase. Share one wake-up across the transcript, including momentum.
    func didScroll() {
        idleAt = .now + .milliseconds(80)
        guard !scrolling else { return }
        scrolling = true
        pointerChanged?(nil)
        Task { [weak self] in
            while let deadline = self?.idleAt, deadline > .now {
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { break }
            }
            self?.scrolling = false
            self?.didStopScrolling?()
            self?.refreshPointer()
        }
    }

    func refreshPointer() {
        guard !scrolling else { return }
        view?.refreshPointer()
    }

    func acceptsHover(duringScroll: Bool) -> Bool {
        containsPointer && (duringScroll || !scrolling)
    }

    func visibleRect(in target: NSView) -> NSRect {
        guard let view, let window = view.window, window === target.window else { return .zero }
        return target.visibleRect.intersection(target.convert(view.interactionRect, from: view))
    }
}

extension EnvironmentValues {
    @Entry var transcriptHoverRegion: TranscriptHoverRegion? = nil
}

extension View {
    func transcriptHoverViewport(active: Bool = true, native: Bool = false) -> some View {
        modifier(TranscriptViewport(active: active, native: native))
    }
    func onTranscriptHover(duringScroll: Bool = true, _ changed: @escaping (Bool) -> Void) -> some View {
        modifier(TranscriptHover(duringScroll: duringScroll, changed: changed))
    }
}

private struct TranscriptViewport: ViewModifier {
    let active: Bool
    let native: Bool
    @State private var region = TranscriptHoverRegion()

    func body(content: Content) -> some View {
        Group {
            if native { content }
            else {
                content.onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in
                    region.didScroll()
                }
            }
        }
            .environment(\.transcriptHoverRegion, region)
            .background {
                GeometryReader { _ in
                    TranscriptViewportProbe(region: region, active: active)
                }
                .accessibilityHidden(true)
            }
    }
}

private struct TranscriptHover: ViewModifier {
    @Environment(\.transcriptHoverRegion) private var region
    @State private var inside = false
    let duringScroll: Bool
    let changed: (Bool) -> Void

    func body(content: Content) -> some View {
        content.onHover { inside = $0 }
            .onChange(of: inside && (region?.acceptsHover(duringScroll: duringScroll) ?? true)) { _, active in changed(active) }
            .onDisappear { if inside { inside = false; changed(false) } }
    }
}

private struct TranscriptViewportProbe: NSViewRepresentable {
    let region: TranscriptHoverRegion
    let active: Bool

    func makeNSView(context: Context) -> TranscriptViewportView {
        let view = TranscriptViewportView()
        view.region = region
        region.view = view
        return view
    }

    func updateNSView(_ view: TranscriptViewportView, context: Context) { view.active = active }
}

private final class TranscriptViewportView: WindowPointerRegionView {
    var active = true {
        didSet { if active != oldValue { updateRegion() } }
    }
    weak var region: TranscriptHoverRegion?
    private var pointerOnScreen: NSPoint?

    var interactionRect: NSRect {
        guard active, let window else { return .zero }
        // The background is already laid out within SwiftUI's bar and composer insets.
        // Full-size windows can extend that frame into AppKit's native toolbar.
        let exposed = bounds.intersection(visibleRect).intersection(convert(window.contentLayoutRect, from: nil))
        return exposed.isEmpty ? .zero : exposed
    }

    override func windowPointerMoved(to point: NSPoint?) {
        pointerOnScreen = point.flatMap { window?.convertPoint(toScreen: $0) }
        guard let region else { return }
        let inside = point.map { interactionRect.contains(convert($0, from: nil)) } ?? false
        if region.containsPointer != inside { region.containsPointer = inside }
        if !region.scrolling { region.pointerChanged?(inside ? point : nil) }
    }

    func refreshPointer() {
        guard let window, let region, !region.scrolling else { return }
        let point = pointerOnScreen.map(window.convertPoint(fromScreen:))
        region.pointerChanged?(point.flatMap { interactionRect.contains(convert($0, from: nil)) ? $0 : nil })
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRegion()
    }

    override func layout() {
        super.layout()
        updateRegion()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateRegion()
    }

    private func updateRegion() {
        let rect = interactionRect
        // Layout can expose or cover a stationary pointer without generating a mouse event.
        // Publish after the current SwiftUI layout pass.
        guard region?.frameInWindow != convert(rect, to: nil) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let region, region.view === self else { return }
            let rect = interactionRect
            region.frameInWindow = convert(rect, to: nil)
            if let window {
                let point = pointerOnScreen.map(window.convertPoint(fromScreen:))
                    ?? (window.isKeyWindow ? window.mouseLocationOutsideOfEventStream : nil)
                windowPointerMoved(to: point)
            } else { windowPointerMoved(to: nil) }
        }
    }
}
