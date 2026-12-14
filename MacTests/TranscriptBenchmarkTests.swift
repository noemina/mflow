#if MFLOW_TRANSCRIPT_BENCHMARK
import AppKit
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

private enum Renderer: String, CaseIterable {
    case swiftUI, cached, appKitToolbar, webKit, mounted, prewarmed, prewarmedAppKit, minimal, hosted, native
}

/// Test-only table, retained across changes of ChannelScreen identity. The workload is
/// immutable, plain-text posts with alternating authors and no unread markers.
@MainActor
private final class TranscriptTable: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let renderer: Renderer
    let store: ChatStore
    let table = NSTableView()
    let scroll = NSScrollView()
    private let column = NSTableColumn(identifier: .init("message"))
    private var channel: MMChannel?
    private var posts: [MMPost] = []
    private var heights: [String: CGFloat] = [:]
    private var measuredWidth: CGFloat = 0
    private(set) var reusedCells = 0
    private(set) var heightHits = 0
    private let sizingText = NSTextField(wrappingLabelWithString: "")
    private var sizingHost: NSHostingView<ChannelMessageRow>?

    init(_ renderer: Renderer, store: ChatStore) {
        self.renderer = renderer
        self.store = store
        super.init()
        table.headerView = nil
        table.intercellSpacing = .zero
        table.style = .plain
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.delegate = self
        table.dataSource = self
        table.selectionHighlightStyle = .none
        scroll.hasVerticalScroller = true
        scroll.documentView = table
    }

    func show(_ channel: MMChannel, _ posts: [MMPost]) {
        guard scroll.contentSize.width > 1, scroll.contentSize.height > 1 else { return }
        let width = floor(scroll.contentSize.width)
        guard self.channel?.id != channel.id || measuredWidth != width else { return }
        if width != measuredWidth { heights.removeAll(); measuredWidth = width }
        let oldCount = self.posts.count
        self.channel = channel
        self.posts = Array(posts.suffix(40))
        column.width = width
        if oldCount != self.posts.count {
            table.reloadData()
        } else {
            // A full reload discards the hosted views. Rebind existing rows in place.
            table.enumerateAvailableRowViews { rowView, index in
                guard let cell = rowView.view(atColumn: 0) as? NSView else { return }
                self.bind(cell, to: self.posts[index])
                self.reusedCells += 1
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.noteHeightOfRows(withIndexesChanged: IndexSet(self.posts.indices))
            }
        }
        if !self.posts.isEmpty { table.scrollRowToVisible(self.posts.count - 1) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { posts.count }

    private func message(_ post: MMPost) -> ChannelMessageRow {
        ChannelMessageRow(post: post, channel: channel!, context: posts, store: store, grouped: false)
    }

    private func configure(_ field: NSTextField, _ post: MMPost) {
        let author = store.users[post.userID]?.displayName ?? post.userID
        let text = NSMutableAttributedString(string: author + "  " + post.createdAt.formatted(date: .omitted, time: .shortened) + "\n",
                                             attributes: [.font: NSFont.boldSystemFont(ofSize: 13)])
        text.append(NSAttributedString(string: post.message, attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        field.drawsBackground = post.id == posts.last?.id
        field.backgroundColor = post.channelID == "dm" ? .magenta : .cyan
        field.attributedStringValue = text
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let post = posts[row]
        if let height = heights[post.id] { heightHits += 1; return height }
        let height: CGFloat
        if renderer == .hosted {
            let view = message(post)
            let host = sizingHost ?? NSHostingView(rootView: view)
            sizingHost = host
            host.rootView = view
            host.setFrameSize(NSSize(width: measuredWidth, height: 60))
            height = host.intrinsicContentSize.height
        } else {
            configure(sizingText, post)
            height = sizingText.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: measuredWidth, height: 10000)).height + 14
        }
        let rounded = max(52, ceil(height))
        heights[post.id] = rounded
        return rounded
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier(renderer.rawValue)
        if let cell = tableView.makeView(withIdentifier: id, owner: self) {
            bind(cell, to: posts[row])
            reusedCells += 1
            return cell
        }
        let cell: NSView
        if renderer == .hosted {
            cell = NSHostingView(rootView: message(posts[row]))
        } else {
            let field = NSTextField(wrappingLabelWithString: "")
            configure(field, posts[row])
            cell = field
        }
        cell.identifier = id
        return cell
    }

    private func bind(_ cell: NSView, to post: MMPost) {
        if let host = cell as? NSHostingView<ChannelMessageRow> {
            host.rootView = message(post)
        } else if let field = cell as? NSTextField {
            configure(field, post)
        }
    }
}

private struct TablePane: NSViewRepresentable {
    let controller: TranscriptTable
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
        container.addSubview(controller.scroll)
        return container
    }

    func updateNSView(_ container: Container, context: Context) {
        container.update = { [weak container] in
            guard let container, container.window != nil, controller.scroll.superview === container else { return }
            controller.scroll.frame = container.bounds
            controller.show(channel, posts)
        }
        container.needsLayout = true
    }

    static func dismantleNSView(_ container: Container, coordinator: ()) {
        container.update = nil
    }
}

/// Upper bound for caching the immutable fixture's last two transcripts.
/// Only message rows survive a switch. Actions, input and read state stay outside.
@MainActor
private final class MountedTranscripts {
    private var hosts: [String: NSView] = [:]
    private(set) var hits = 0

    func pane(_ channel: MMChannel, _ posts: [MMPost], store: ChatStore) -> AnyView {
        if let host = hosts[channel.id] {
            hits += 1
            return AnyView(Pane(host: host))
        }
        let host = NSHostingView(rootView: ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(posts.suffix(40)) { post in
                    ChannelMessageRow(post: post, channel: channel, context: posts, store: store, grouped: false)
                }
            }.padding(.horizontal, 8)
        }.defaultScrollAnchor(.bottom))
        host.sizingOptions = []
        hosts[channel.id] = host
        return AnyView(Pane(host: host))
    }

    private struct Pane: NSViewRepresentable {
        let host: NSView
        func makeNSView(context: Context) -> NSView {
            let container = NSView()
            host.frame = container.bounds
            host.autoresizingMask = [.width, .height]
            container.addSubview(host)
            return container
        }
        func updateNSView(_ container: NSView, context: Context) {}
    }
}

@MainActor
final class TranscriptBenchmarkTests: XCTestCase {
    func testWarmSwitches() async throws {
        try await compare([.swiftUI, .cached])
    }

    func testRotatingChannels() async throws {
        // Same decoded pages, but every switch misses the two-screen cache.
        try await compare([.swiftUI, .cached], channels: ["dm", "software", "direct", "general"])
    }

    func testRendererExperiments() async throws {
        try await compare(Renderer.allCases.filter { $0 != .swiftUI && $0 != .cached })
    }

    private func compare(_ renderers: [Renderer], channels: [String] = ["dm", "software"]) async throws {
        var results: [Renderer: [Double]] = [:]
        // Repeat in reverse order to balance startup and machine load across renderers.
        for renderer in renderers + renderers.reversed() {
            let samples = try await measureSwitches(renderer, channels: channels)
            results[renderer, default: []] += samples
        }
        for renderer in renderers {
            let times = try XCTUnwrap(results[renderer]).sorted()
            let n = times.count
            XCTAssertEqual(n, 40)
            guard n == 40 else { continue }
            let median = (times[n / 2 - 1] + times[n / 2]) / 2
            let p95 = times[Int(ceil(0.95 * Double(n))) - 1]
            print("Transcript benchmark \(renderer.rawValue) channels=\(channels.count) n=\(n) median=\(median) p95=\(p95) ms")
        }
    }

    private func measureSwitches(_ renderer: Renderer, channels: [String]) async throws -> [Double] {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let store = ChatStore()
        var snapshot = try PresentationFixture.snapshot()
        snapshot.inbox?.items = []
        snapshot.inbox?.skim = []
        for id in channels {
            snapshot.inbox?.memberships[id]?.lastViewedAt = .distantFuture
            snapshot.history[id] = try PresentationFixture.decode((0..<80).map { i in
                let body = "\(id) message \(i)" + (i.isMultiple(of: 4) ? "\nA second line of text for a taller row." : "")
                return PresentationFixture.post(id + String(i), i.isMultiple(of: 2) ? "sam" : "alex", body, i, in: id)
            })
        }
        store.apply(snapshot, client: client)
        let controller = TranscriptTable(renderer, store: store)
        let web = renderer == .webKit ? WebTranscript(store: store) : nil
        try await web?.prepare()
        let mounted = MountedTranscripts()
        let replacement: TranscriptReplacement = { channel, posts in
            if let web { return web.pane(channel, posts) }
            if renderer == .mounted { return mounted.pane(channel, posts, store: store) }
            if renderer == .minimal {
                return AnyView(Text(verbatim: posts.last?.message ?? "").textSelection(.enabled)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .overlay(alignment: .bottomTrailing) {
                        Color(nsColor: channel.id == "dm" ? .magenta : .cyan).frame(width: 20, height: 12)
                    })
            }
            return AnyView(TablePane(controller: controller, channel: channel, posts: posts))
        }
        var workspace = ConversationView(store: store)
        let native = renderer == .appKitToolbar || renderer == .prewarmedAppKit ? BenchmarkToolbar(store: store) : nil
        workspace.benchmarkNativeToolbar = native != nil
        workspace.benchmarkSingleScreen = renderer != .cached
        if renderer == .prewarmed || renderer == .prewarmedAppKit {
            // Optimistic whole-screen control. Each screen gets its own immutable
            // fixture so a background screen cannot read the active channel's posts.
            let screens = ["dm", "software"].map { id -> ChatStore in
                let other = ChatStore()
                other.apply(snapshot, client: client)
                other.select(id)
                return other
            }
            workspace.benchmarkChannel = { selectedID in
                AnyView(ZStack {
                    ForEach(screens, id: \.selectedID) { other in
                        if let id = other.selectedID, let channel = other.channel(withID: id) {
                            let active = selectedID == id
                            ChannelScreen(store: other, channel: channel, independent: false)
                                .opacity(active ? 1 : 0)
                                .allowsHitTesting(active)
                                .accessibilityHidden(!active)
                        }
                    }
                }.navigationTitle(store.channel(withID: selectedID)?.workspaceTitle ?? ""))
            }
        }
        let standardRows = renderer == .swiftUI || renderer == .cached || renderer == .prewarmed || native != nil
        let root = workspace.environment(\.transcriptReplacement, standardRows ? nil : replacement)
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 650),
                              styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        if let native {
            // SwiftUI replaces the toolbar if the host is the window's root controller.
            // Keep AppKit in charge of the window and host the workspace as a child.
            let frame = NSRect(x: 0, y: 0, width: 1050, height: 650)
            let owner = NSViewController()
            owner.view = NSView(frame: frame)
            owner.addChild(host)
            host.sizingOptions = []
            host.view.frame = frame
            host.view.autoresizingMask = [.width, .height]
            owner.view.addSubview(host.view)
            window.contentViewController = owner
            window.toolbar = native.toolbar
        } else {
            window.contentViewController = host
        }
        // Installing the controller can resize an existing window to its fitting size.
        window.setContentSize(.init(width: 1050, height: 650))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.center()
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(250))
        let probe = TranscriptFrameProbe()
        XCTAssertEqual(host.view.bounds.width, 1050, accuracy: 1)
        print("Measuring \(renderer.rawValue) transcript")
        let stream = try await probe.start(window: window)
        defer { stream.stopCapture { _ in } }
        var samples: [Double] = []
        for i in 0..<24 {
            let id = channels[i % channels.count]
            let expected = id + " message 79"
            let channel = try XCTUnwrap(store.channel(withID: id))
            let start = mach_absolute_time()
            store.select(id)
            if let native {
                window.title = (channel.isDM ? "" : "# ") + channel.workspaceTitle
                window.subtitle = channel.isDM ? "Direct message" : "Public channel"
                native.select(channel)
            }
            let deadline = ContinuousClock.now + .seconds(3)
            while probe.elapsed(dm: channel.isDM, since: start) == nil {
                try await Task.sleep(for: .milliseconds(5))
                if let error = web?.error { XCTFail(error); return [] }
                if probe.suspended && ContinuousClock.now > deadline - .seconds(2) {
                    throw XCTSkip("Display capture suspended. Run with an unlocked desktop.")
                }
                guard ContinuousClock.now < deadline else {
                    XCTFail("Missing \(renderer.rawValue) frame for \(expected) at switch \(i)")
                    return []
                }
            }
            let elapsed = try XCTUnwrap(probe.elapsed(dm: channel.isDM, since: start))
            if i >= 4 { samples.append(elapsed) }
            try await Task.sleep(for: .milliseconds(100))
            if renderer == .cached, i >= 4 { XCTAssertEqual(store.opening.reusedTranscript, channels.count == 2) }
            if let native {
                XCTAssertTrue(window.toolbar === native.toolbar)
                XCTAssertEqual(native.selectedID, id)
                XCTAssertEqual(native.readMenuChannelID, id)
                XCTAssertEqual(native.inboxEnabled, !channel.isDM)
                let search = try XCTUnwrap(native.toolbar.items.first { $0.label == "Search" })
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(search.action), to: search.target, from: search))
                XCTAssertEqual(native.lastCommand?.channelID, id)
            }
            if let web { XCTAssertEqual(web.visibleMessage, expected) }
            else { XCTAssertTrue(contains(expected, in: host.view)) }
        }
        if renderer == .mounted { XCTAssertGreaterThan(mounted.hits, 0) }
        if renderer == .hosted || renderer == .native {
            XCTAssertGreaterThan(controller.reusedCells, 0)
            XCTAssertGreaterThan(controller.heightHits, 0)
        }
        return samples
    }

    private func contains(_ text: String, in view: NSView) -> Bool {
        guard !view.isHiddenOrHasHiddenAncestor, view.alphaValue > 0, !view.visibleRect.isEmpty else { return false }
        let value = view.accessibilityValue()
        let string = (value as? String) ?? (value as? NSAttributedString)?.string ?? view.accessibilityLabel()
        return string?.hasSuffix(text) == true || view.subviews.contains { contains(text, in: $0) }
    }
}
#endif
