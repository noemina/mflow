#if MFLOW_TRANSCRIPT_BENCHMARK
import SwiftUI
import WebKit
@testable import MFlow
import MFlowCore

/// One local document per benchmark window. Only the plain-text fixture rows change.
@MainActor
final class WebTranscript {
    private let store: ChatStore
    private let webView: WKWebView
    private var channelID: String?
    private var lastMessage: String?
    private(set) var error: String?

    init(store: ChatStore) {
        self.store = store
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // Changing ChannelScreen identity momentarily detaches this one document.
        // Keep its JavaScript and layout running through that handoff.
        configuration.preferences.inactiveSchedulingPolicy = .none
        webView = WKWebView(frame: .zero, configuration: configuration)
    }

    func prepare() async throws {
        webView.loadHTMLString("""
            <!doctype html>
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            <style>
              :root { color-scheme: light dark }
              body { margin: 0; font: 13px/16px -apple-system }
              main { height: 100vh; overflow: auto; display: flex; flex-direction: column-reverse }
              section { flex-shrink: 0 }
              article { position: relative; box-sizing: border-box; min-height: 52px; padding: 7px 12px;
                        white-space: pre-wrap; overflow-wrap: anywhere }
              article:last-child::after { content: ""; position: absolute; right: 0; bottom: 7px;
                                          width: 20px; height: 12px; background: var(--marker) }
            </style>
            <main><section></section></main>
            """, baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(10)
        while webView.isLoading {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
        let ready = try await webView.evaluateJavaScript("!!document.querySelector('section')", contentWorld: .defaultClient)
        guard ready as? Bool == true else { throw URLError(.cannotParseResponse) }
    }

    func pane(_ channel: MMChannel, _ posts: [MMPost]) -> AnyView {
        AnyView(Pane(controller: self, channel: channel, posts: posts))
    }

    var visibleMessage: String? {
        guard webView.window?.isVisible == true, !webView.isHiddenOrHasHiddenAncestor,
              !webView.visibleRect.isEmpty else { return nil }
        return lastMessage
    }

    private func show(_ channel: MMChannel, _ posts: [MMPost]) {
        guard channelID != channel.id else { return }
        channelID = channel.id
        lastMessage = nil
        error = nil
        let rows = posts.suffix(40).map { post in
            let author = store.users[post.userID]?.displayName ?? post.userID
            return [author + "  " + post.createdAt.formatted(date: .omitted, time: .shortened), post.message]
        }
        // Use structured arguments and textContent so message text can never become markup.
        webView.callAsyncJavaScript("""
            const list = document.querySelector("section");
            list.style.setProperty("--marker", marker);
            while (list.childElementCount > rows.length) list.lastElementChild.remove();
            rows.forEach(([header, message], i) => {
                let row = list.children[i];
                if (!row) {
                    row = document.createElement("article");
                    row.append(document.createElement("b"), document.createElement("div"));
                    list.append(row);
                }
                row.firstElementChild.textContent = header;
                row.lastElementChild.textContent = message;
            });
            list.parentElement.scrollTop = 0;
            const last = list.lastElementChild;
            const bounds = last.getBoundingClientRect();
            if (!(bounds.width > 0 && bounds.height > 0 && bounds.top >= 0 && bounds.bottom <= innerHeight + 1))
                throw new Error("Newest WebKit row outside viewport");
            return last.lastElementChild.textContent;
            """, arguments: ["rows": rows, "marker": channel.id == "dm" ? "#ff00ff" : "#00ffff"],
            in: nil, in: .defaultClient) { [weak self] result in
                guard let self, self.channelID == channel.id else { return }
                switch result {
                case .success(let value): self.lastMessage = value as? String
                case .failure(let error): self.error = String(describing: error)
                }
            }
    }

    private struct Pane: NSViewRepresentable {
        let controller: WebTranscript
        let channel: MMChannel
        let posts: [MMPost]

        final class Container: NSView {
            var update: (() -> Void)?
            override func layout() {
                super.layout()
                update?()
            }
        }

        func makeNSView(context: Context) -> Container {
            let container = Container()
            container.addSubview(controller.webView)
            return container
        }

        func updateNSView(_ container: Container, context: Context) {
            container.update = { [weak container] in
                guard let container, container.window != nil, !container.bounds.isEmpty,
                      controller.webView.superview === container else { return }
                controller.webView.frame = container.bounds
                controller.show(channel, posts)
            }
            container.needsLayout = true
        }

        static func dismantleNSView(_ container: Container, coordinator: ()) {
            container.update = nil
        }
    }
}
#endif
