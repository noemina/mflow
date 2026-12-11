import AppKit

/// Titlebar controls can take over tracking without delivering an enter or exit to
/// the document. Share a passive observer across the interested views in each window.
class WindowPointerRegionView: NSView {
    private var pointer: WindowPointerObserver?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pointer = window.map(WindowPointerObserver.observer)
        pointer?.regions.add(self)
        windowPointerMoved(to: nil)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        pointer?.regions.remove(self)
        pointer = nil
        super.viewWillMove(toWindow: newWindow)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func windowPointerMoved(to point: NSPoint?) {}
}

@MainActor private final class WindowPointerObserver: NSResponder {
    private static let windows = NSMapTable<NSWindow, WindowPointerObserver>.weakToWeakObjects()
    let regions = NSHashTable<WindowPointerRegionView>.weakObjects()
    private weak var window: NSWindow?
    private weak var frameView: NSView?
    private var boundary: NSTrackingArea?
    private var monitor: Any?
    private var lastPoint: NSPoint?

    static func observer(for window: NSWindow) -> WindowPointerObserver {
        if let existing = windows.object(forKey: window) { return existing }
        let observer = WindowPointerObserver(window: window)
        windows.setObject(observer, forKey: window)
        return observer
    }

    private init(window: NSWindow) {
        self.window = window
        super.init()
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(resigned), name: NSWindow.didResignKeyNotification, object: window)
        notifications.addObserver(self, selector: #selector(resigned), name: NSApplication.didResignActiveNotification, object: nil)
        // Track the window boundary once so moving directly onto the desktop clears the highlight.
        frameView = window.contentView?.superview
        if let frameView {
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited, .mouseMoved], owner: self, userInfo: nil)
            frameView.addTrackingArea(area)
            boundary = area
        }
        let events: NSEvent.EventTypeMask = [.mouseMoved, .mouseEntered, .mouseExited, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.moved(event)
            return event
        }
    }
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let boundary { frameView?.removeTrackingArea(boundary) }
    }

    private func moved(_ event: NSEvent) {
        guard let window, window.isVisible else { publish(nil); return }
        if event.window === window {
            publish(event.locationInWindow)
        } else if event.window == nil, window.isKeyWindow {
            // AppKit can send windowless events while moving over toolbar chrome.
            let point = window.mouseLocationOutsideOfEventStream
            let front = NSWindow.windowNumber(at: window.convertPoint(toScreen: point), belowWindowWithWindowNumber: 0)
            publish(front == window.windowNumber ? point : nil)
        } else {
            publish(nil)
        }
    }

    @objc private func resigned(_ notification: Notification) {
        lastPoint = nil
        for region in regions.allObjects { region.windowPointerMoved(to: nil) }
    }

    override func mouseMoved(with event: NSEvent) { moved(event) }
    override func mouseEntered(with event: NSEvent) { moved(event) }
    override func mouseExited(with event: NSEvent) { publish(nil) }

    private func publish(_ point: NSPoint?) {
        guard point != lastPoint else { return }
        lastPoint = point
        for region in regions.allObjects { region.windowPointerMoved(to: point) }
    }
}
