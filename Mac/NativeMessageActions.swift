import AppKit
import MFlowCore
import SwiftUI

/// Native cells only mount the action buttons on demand. Keep their anchor
/// alive until reuse so an open menu or emoji picker survives mouse exit.
@MainActor
final class NativeMessageActions {
    private struct Content {
        let controls: MessageControls
        let environment: EnvironmentValues
    }

    @MainActor @Observable
    fileprivate final class Presentation {
        var hovered = false
        var emojiPicker = false
    }

    private struct Overlay: View {
        let content: Content
        @Bindable var presentation: Presentation

        var body: some View {
            content.controls.bar(hovered: $presentation.hovered, emojiPicker: $presentation.emojiPicker)
                .fixedSize()
                .environment(\.self, content.environment)
        }
    }

    private final class Host: NSHostingView<Overlay> {
        // An invisible hosting view must not intercept text or attachment clicks.
        override func hitTest(_ point: NSPoint) -> NSView? {
            let state = rootView.presentation
            return state.hovered || state.emojiPicker ? super.hitTest(point) : nil
        }
    }

    private weak var cell: NSTableCellView?
    private var content: Content?
    private var host: Host?

    init(cell: NSTableCellView) { self.cell = cell }

    func bind(post: MMPost, channel: MMChannel, grouped: Bool, store: ChatStore,
              environment: EnvironmentValues, openThread: (() -> Void)?) {
        guard environment.postActions?.active != false else { reset(); return }
        if content?.controls.post.id != post.id { reset() }
        let controls = MessageControls(post: post, channel: channel, store: store, grouped: grouped, openThread: openThread)
        let next = Content(controls: controls, environment: environment)
        content = next
        if let host {
            host.rootView = Overlay(content: next, presentation: host.rootView.presentation)
            host.setFrameSize(host.fittingSize)
            layout()
        }
    }

    func reset() {
        if let host {
            host.removeFromSuperview()
            self.host = nil
            cell?.needsDisplay = true
        }
        content = nil
    }

    private func mount() -> Presentation? {
        if let host { return host.rootView.presentation }
        guard let cell, let content else { return nil }
        let state = Presentation()
        let host = Host(rootView: Overlay(content: content, presentation: state))
        self.host = host
        cell.addSubview(host)
        host.setFrameSize(host.fittingSize)
        layout()
        return state
    }

    func setHovered(_ hovered: Bool) {
        let state = hovered ? mount() : host?.rootView.presentation
        guard let state, state.hovered != hovered else { return }
        state.hovered = hovered
        cell?.needsDisplay = true
    }

    func layout() {
        guard let cell, let host else { return }
        host.setFrameOrigin(NSPoint(x: cell.bounds.maxX - host.frame.width - 8, y: 0))
    }

    func drawHighlight() {
        guard let cell, host?.rootView.presentation.hovered == true else { return }
        NSColor.labelColor.withAlphaComponent(0.035).setFill()
        NSBezierPath(roundedRect: cell.bounds.insetBy(dx: 8, dy: 0), xRadius: 12, yRadius: 12).fill()
    }

    func menu() -> NSMenu? {
        guard let content else { return nil }
        let menu = content.controls.menu { [weak self] in
            guard let self, self.content?.controls.post.id == content.controls.post.id else { return }
            self.mount()?.emojiPicker = true
        }
        return NSHostingMenu(rootView: menu.environment(\.self, content.environment))
    }
}
