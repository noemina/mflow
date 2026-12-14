#if MFLOW_TRANSCRIPT_BENCHMARK
import AppKit
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

/// Test-only table, retained across changes of ChannelScreen identity. The workload is
/// immutable, plain-text posts with alternating authors and no unread markers.
@MainActor
private final class TranscriptTable: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    enum Renderer: String, CaseIterable { case swiftUI, hosted, native }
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

@MainActor
final class TranscriptBenchmarkTests: XCTestCase {
    func testWarmSwitches() async throws {
        let renderers = TranscriptTable.Renderer.allCases
        var results: [TranscriptTable.Renderer: [Double]] = [:]
        // Repeat in reverse order to balance startup and machine load across renderers.
        for renderer in renderers + renderers.reversed() {
            let samples = try await measureSwitches(renderer)
            results[renderer, default: []] += samples
        }
        for renderer in renderers {
            let times = try XCTUnwrap(results[renderer]).sorted()
            let n = times.count
            let median = (times[n / 2 - 1] + times[n / 2]) / 2
            let p95 = times[Int(ceil(0.95 * Double(n))) - 1]
            print("Transcript benchmark \(renderer.rawValue) n=\(n) median=\(median) p95=\(p95) ms")
        }
    }

    private func measureSwitches(_ renderer: TranscriptTable.Renderer) async throws -> [Double] {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let store = ChatStore()
        var snapshot = try PresentationFixture.snapshot()
        for id in ["dm", "software"] {
            snapshot.inbox?.memberships[id]?.lastViewedAt = .distantFuture
            snapshot.history[id] = try PresentationFixture.decode((0..<80).map { i in
                let body = "\(id) message \(i)" + (i.isMultiple(of: 4) ? "\nA second line of text for a taller row." : "")
                return PresentationFixture.post(id + String(i), i.isMultiple(of: 2) ? "sam" : "alex", body, i, in: id)
            })
        }
        store.apply(snapshot, client: client)
        let controller = TranscriptTable(renderer, store: store)
        let table: TranscriptReplacement = { channel, posts in
            AnyView(TablePane(controller: controller, channel: channel, posts: posts))
        }
        let root = ConversationView(store: store)
            .environment(\.transcriptReplacement, renderer == .swiftUI ? nil : table)
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 650),
                              styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.contentViewController = host
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.center()
        window.makeKeyAndOrderFront(nil)
        var samples: [Double] = []
        for i in 0..<24 {
            let id = i.isMultiple(of: 2) ? "dm" : "software"
            let expected = id + " message 79"
            let start = CACurrentMediaTime()
            store.select(id)
            var elapsed: Double
            repeat {
                try await Task.sleep(for: .milliseconds(2))
                elapsed = (CACurrentMediaTime() - start) * 1000
                if contains(expected, in: host.view) { break }
                if elapsed > 1500 {
                    throw BenchmarkError.missingMessage(renderer.rawValue, expected)
                }
            } while true
            if i >= 4 { samples.append(elapsed) }
            try await Task.sleep(for: .milliseconds(100))
        }
        if renderer != .swiftUI {
            XCTAssertGreaterThan(controller.reusedCells, 0)
            XCTAssertGreaterThan(controller.heightHits, 0)
        }
        return samples
    }

    private enum BenchmarkError: Error {
        case missingMessage(String, String)
    }

    private func contains(_ text: String, in view: NSView) -> Bool {
        guard !view.isHiddenOrHasHiddenAncestor, !view.visibleRect.isEmpty else { return false }
        let value = view.accessibilityValue()
        let string = (value as? String) ?? (value as? NSAttributedString)?.string ?? view.accessibilityLabel()
        return string?.hasSuffix(text) == true || view.subviews.contains { contains(text, in: $0) }
    }
}
#endif
