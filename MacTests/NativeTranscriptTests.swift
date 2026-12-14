import AppKit
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

@MainActor
final class NativeTranscriptTests: XCTestCase {
    private func post(_ index: Int, text: String? = nil) throws -> MMPost {
        try PresentationFixture.decode(PresentationFixture.post("p\(index)", "alex", text ?? "Row \(index)", index, in: "dm"))
    }

    private func model(_ posts: [MMPost], store: ChatStore, position: TranscriptPosition) throws -> NativeTranscript {
        let channel = try XCTUnwrap(PresentationFixture.snapshot().channels.first { $0.id == "dm" })
        let items = posts.map { post in
            TranscriptItem(.message(post.id), post: post, candidate: true) {
                ChannelMessageRow(post: post, channel: channel, context: posts, store: store, grouped: false)
            }
        }
        return NativeTranscript(store: store, channel: channel, posts: posts, items: items,
                                request: position, interacted: {}, viewport: { _ in })
    }

    func testAnchorSurvivesPagingEditingResizeAndDeletion() throws {
        let store = ChatStore()
        var posts = try (10..<60).map { try post($0) }
        var request = TranscriptPosition()
        let view = TranscriptTableView(frame: NSRect(x: 0, y: 0, width: 640, height: 310))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { view.detach(); window.close() }
        func update() throws {
            view.apply(try model(posts, store: store, position: request), environment: EnvironmentValues())
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        try update()
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, table.rect(ofRow: 49).maxY, accuracy: 1)
        request.scrollTo(id: "p30", anchor: .top)
        try update()
        XCTAssertEqual(scroll.documentVisibleRect.minY, table.rect(ofRow: 20).minY, accuracy: 1)
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + 11))
        scroll.reflectScrolledClipView(clip)
        let original = try XCTUnwrap(table.view(atColumn: 0, row: 20, makeIfNecessary: true) as? NativeMessageCell)
        posts.insert(contentsOf: try (0..<10).map { try post($0) }, at: 0)
        try update()
        XCTAssertEqual(clip.bounds.minY, table.rect(ofRow: 30).minY + 11, accuracy: 1)
        XCTAssertTrue(original === table.view(atColumn: 0, row: 30, makeIfNecessary: true))
        posts[12] = try post(12, text: String(repeating: "Something with more wrapping. ", count: 14))
        try update()
        XCTAssertEqual(clip.bounds.minY, table.rect(ofRow: 30).minY + 11, accuracy: 1)
        let wideHeight = table.rect(ofRow: 12).height
        window.setContentSize(NSSize(width: 340, height: 310))
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(table.rect(ofRow: 12).height, wideHeight)
        XCTAssertEqual(clip.bounds.minY, table.rect(ofRow: 30).minY + 11, accuracy: 1)
        let oldTop = clip.bounds.minY
        posts.remove(at: 30)
        try update()
        XCTAssertEqual(clip.bounds.minY, oldTop, accuracy: 1)
        request.bottom()
        try update()
        posts.append(try post(60))
        try update()
        XCTAssertEqual(clip.bounds.maxY, table.rect(ofRow: posts.count - 1).maxY, accuracy: 1)
    }

    func testOnlyTheHoveredRowTracksLinksAndScrollingClearsThem() throws {
        let store = ChatStore()
        let posts = try (0..<20).map { try post($0, text: "See https://example.org/\($0)") }
        let view = TranscriptTableView(frame: NSRect(x: 0, y: 0, width: 600, height: 310))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { view.detach(); window.close() }
        var environment = EnvironmentValues()
        let region = TranscriptHoverRegion()
        environment.transcriptHoverRegion = region
        view.apply(try model(posts, store: store, position: TranscriptPosition()), environment: environment)
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        func links() -> [URL] {
            var urls = [URL]()
            table.enumerateAvailableRowViews { row, _ in
                guard let cell = row.view(atColumn: 0) as? NativeMessageCell else { return }
                for case let tracker as MessageLinkTrackingView in cell.subviews where tracker.mode == .inline {
                    urls += tracker.regions.map(\.url)
                }
            }
            return urls
        }
        XCTAssertTrue(links().isEmpty)
        for index in [18, 19] {
            let point = NSPoint(x: 95, y: table.rect(ofRow: index).midY)
            region.pointerChanged?(table.convert(point, to: nil))
            XCTAssertEqual(links().map(\.lastPathComponent), [String(index)])
        }
        region.didScroll()
        XCTAssertTrue(links().isEmpty)
    }

    func testScrollingRestoresTextControlsOnClickAndOnIdle() async throws {
        let store = ChatStore()
        let posts = try (0..<45).map { try post($0) }
        let view = TranscriptTableView(frame: NSRect(x: 0, y: 0, width: 610, height: 310))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { view.detach(); window.close() }
        var environment = EnvironmentValues()
        let region = TranscriptHoverRegion()
        environment.transcriptHoverRegion = region
        environment.accessibilityEnabled = false
        var opened: URL?
        var openedDuringScroll = false
        environment.openURL = OpenURLAction { url in
            opened = url
            openedDuringScroll = region.scrolling
            return .handled
        }
        let snapshot = try model(posts, store: store, position: TranscriptPosition())
        view.apply(snapshot, environment: environment)
        view.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        region.didScroll()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let first = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NativeMessageCell)
        let next = try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NativeMessageCell)
        if !NSWorkspace.shared.isVoiceOverEnabled {
            XCTAssertTrue(first.controlsDeferred)
            XCTAssertTrue(next.controlsDeferred)
        }
        let point = first.convert(NSPoint(x: 70, y: 13), to: nil)
        region.didScroll()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.postEvent(event, atStart: false)
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while (opened == nil || region.scrolling), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(opened, MessageReference.author("alex").url)
        XCTAssertTrue(openedDuringScroll)
        XCTAssertFalse(next.controlsDeferred)
        XCTAssertTrue(next.subviews.contains { ($0 as? NSTextField)?.isSelectable == true })

        environment.accessibilityEnabled = true
        view.apply(snapshot, environment: environment)
        region.didScroll()
        table.scrollRowToVisible(posts.count - 1)
        let last = try XCTUnwrap(table.view(atColumn: 0, row: posts.count - 1, makeIfNecessary: true) as? NativeMessageCell)
        XCTAssertFalse(last.controlsDeferred)
    }

    func testSwitchingBetweenNativeAndRichRowsPreservesNeighborsAndActions() throws {
        let store = ChatStore()
        var posts = try [post(0), post(1), post(2, text: "Message to @alex")]
        let view = TranscriptTableView(frame: NSRect(x: 0, y: 0, width: 640, height: 350))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { view.detach(); window.close() }
        var environment = EnvironmentValues()
        let region = TranscriptHoverRegion()
        environment.transcriptHoverRegion = region
        func update(saved: Set<String> = []) throws {
            environment.postActions = PostActions(savedIDs: saved, active: true, perform: { _, _ in })
            view.apply(try model(posts, store: store, position: TranscriptPosition()), environment: environment)
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        try update()
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        func cell(_ row: Int) -> NSView? { table.view(atColumn: 0, row: row, makeIfNecessary: true) }
        let first = try XCTUnwrap(cell(0) as? NativeMessageCell)
        XCTAssertNotNil(first.messageActions.menu())
        let count = first.subviews.count
        region.pointerChanged?(first.convert(NSPoint(x: 90, y: 12), to: nil))
        XCTAssertEqual(first.subviews.count, count + 1, "Hover should mount the controls only on demand")
        region.pointerChanged?(nil)
        XCTAssertTrue(cell(1) is NativeMessageCell)
        XCTAssertFalse(cell(2) is NativeMessageCell)
        try update(saved: ["p1"])
        XCTAssertFalse(cell(1) is NativeMessageCell)
        posts[2] = try post(2, text: "Plain text again")
        try update()
        XCTAssertTrue(cell(0) === first)
        XCTAssertTrue(cell(1) is NativeMessageCell)
        XCTAssertTrue(cell(2) is NativeMessageCell)
    }
}
