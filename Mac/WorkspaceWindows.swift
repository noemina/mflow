import AppKit
import SwiftUI

/// Save workspace windows on quit, independent of macOS's global window restoration preference.
@MainActor
final class WorkspaceWindows {
    static let shared = WorkspaceWindows()

    struct Placement: Codable, Equatable {
        let route: JumpRoute?
        let frame: CGRect

        func fitted(to screens: [CGRect]) -> CGRect? {
            guard let primary = screens.first, !frame.isEmpty, !frame.isInfinite else { return nil }
            let screen = screens.max { a, b in
                let left = a.intersection(frame), right = b.intersection(frame)
                return left.width * left.height < right.width * right.height
            } ?? primary
            let bounds = screen.intersects(frame) ? screen : primary
            let width = min(frame.width, bounds.width), height = min(frame.height, bounds.height)
            return CGRect(x: min(max(frame.minX, bounds.minX), bounds.maxX - width),
                          y: min(max(frame.minY, bounds.minY), bounds.maxY - height),
                          width: width, height: height)
        }
    }

    private struct Layout: Codable {
        let account: String
        let windows: [Placement]
    }

    private let defaults: UserDefaults
    private let key = "workspaceWindowLayout"
    private let tracked = NSHashTable<Anchor>.weakObjects()
    private var restored = false
    private var pending: [Placement] = []

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func save(account: String) {
        let windows = tracked.allObjects.compactMap { anchor -> Placement? in
            guard let window = anchor.window, anchor.main || anchor.route != nil else { return nil }
            // Reopen the conversation without triggering another file download or preview.
            if case let .file(channel, post, _) = anchor.route {
                return Placement(route: .message(channelID: channel, postID: post), frame: window.frame)
            }
            return Placement(route: anchor.route, frame: window.frame)
        }
        if let data = try? JSONEncoder().encode(Layout(account: account, windows: windows)) {
            defaults.set(data, forKey: key)
        }
    }

    func clear() {
        pending = []
        defaults.removeObject(forKey: key)
        // A later sign-in must not inherit the previous account's destinations.
        for anchor in tracked.allObjects where !anchor.main { anchor.window?.close() }
    }

    func restore(account: String, openConversation: () -> Void) {
        guard !restored else { return }
        restored = true
        guard let data = defaults.data(forKey: key),
              let layout = try? JSONDecoder().decode(Layout.self, from: data), layout.account == account else { return }
        pending = layout.windows
        if let main = tracked.allObjects.first(where: { $0.main }) { place(main) }
        for placement in layout.windows where placement.route != nil { openConversation() }
    }

    private func place(_ anchor: Anchor) {
        guard let window = anchor.window,
              let index = pending.firstIndex(where: { ($0.route == nil) == anchor.main }) else { return }
        let placement = pending.remove(at: index)
        if let frame = placement.fitted(to: NSScreen.screens.map(\.visibleFrame)) {
            window.setFrame(frame, display: true)
        }
        if let route = placement.route { anchor.route = route }
    }

    final class Anchor: NSView {
        let session: WorkspaceWindows
        let main: Bool
        var route: JumpRoute?
        var ready: ((JumpRoute?) -> Void)?

        init(session: WorkspaceWindows, main: Bool, route: JumpRoute?) {
            self.session = session
            self.main = main
            self.route = route
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            guard let window else { session.tracked.remove(self); return }
            session.tracked.add(self)
            NotificationCenter.default.addObserver(self, selector: #selector(closed), name: NSWindow.willCloseNotification, object: window)
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, session.tracked.contains(self) else { return }
                if main || route == nil { session.place(self) }
                ready?(route)
                ready = nil
            }
        }

        @objc private func closed() { session.tracked.remove(self) }
    }
}

struct WorkspaceWindowAnchor: NSViewRepresentable {
    var session = WorkspaceWindows.shared
    var main = false
    var route: JumpRoute?
    var ready: ((JumpRoute?) -> Void)?

    func makeNSView(context: Context) -> WorkspaceWindows.Anchor {
        let view = WorkspaceWindows.Anchor(session: session, main: main, route: route)
        view.ready = ready
        return view
    }

    func updateNSView(_ view: WorkspaceWindows.Anchor, context: Context) {
        view.route = route
    }
}
