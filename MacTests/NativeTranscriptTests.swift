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

    private func model(_ posts: [MMPost], store: ChatStore, position: TranscriptPosition,
                       viewport: @escaping (TranscriptViewportState) -> Void = { _ in }) throws -> NativeTranscript {
        let channel = try XCTUnwrap(PresentationFixture.snapshot().channels.first { $0.id == "dm" })
        let items = posts.map { post in
            TranscriptItem(.message(post.id), post: post, candidate: true) {
                ChannelMessageRow(post: post, channel: channel, context: posts, store: store, grouped: false)
            }
        }
        return NativeTranscript(store: store, channel: channel, posts: posts, items: items,
                                request: position, interacted: {}, viewport: viewport)
    }

    func testConversationClicksFocusComposer() async throws {
        let store = ChatStore()
        let message = try post(1)
        let base = try model([message], store: store, position: TranscriptPosition())
        let focus = ComposerFocus()
        var pressed = false
        let items = base.items + [TranscriptItem(.replies) {
            HStack {
                Text("Hosted message")
                Spacer()
                Button("Action") { pressed = true }.frame(width: 80)
            }.frame(height: 40)
        }]
        let transcript = NativeTranscript(store: store, channel: base.channel, posts: base.posts, items: items,
                                          request: base.request, interacted: {}, viewport: { _ in })
        let root = VStack {
            transcript
            ChannelComposer(store: store, key: "dm", channelID: "dm", rootID: nil, placeholder: "Message",
                            text: .constant("Draft"), isSending: false, send: {}, autofocus: false)
        }.environment(\.composerFocus, focus).frame(width: 500, height: 350)
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        let editor = try XCTUnwrap(focus.editor)
        func findTable(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { findTable($0) }.first
        }
        let table = try XCTUnwrap(findTable(XCTUnwrap(window.contentView)))
        func click(_ point: NSPoint, count: Int = 1, dragTo end: NSPoint? = nil) async throws {
            window.makeFirstResponder(nil)
            let types: [NSEvent.EventType] = end == nil ? [.leftMouseDown, .leftMouseUp] : [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
            for type in types {
                let location = type == .leftMouseDown ? point : end ?? point
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: table.convert(location, to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: count, pressure: 1))
                NSApp.postEvent(event, atStart: false)
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        try await click(NSPoint(x: 120, y: 200))
        XCTAssertTrue(window.firstResponder === editor, "Empty space")
        try await click(NSPoint(x: 12, y: table.rect(ofRow: 0).midY))
        XCTAssertTrue(window.firstResponder === editor, "Native row margin")
        try await click(NSPoint(x: 65, y: table.rect(ofRow: 0).maxY - 12))
        XCTAssertTrue(window.firstResponder === editor, "Native message text")
        try await click(NSPoint(x: 65, y: table.rect(ofRow: 0).maxY - 12), count: 2)
        let selection = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertFalse(selection === editor)
        XCTAssertFalse(selection.isAutomaticTextReplacementEnabled)
        XCTAssertFalse(selection === window.fieldEditor(false, for: nil), "Selection should not reconfigure the shared field editor")
        XCTAssertGreaterThan(selection.selectedRange().length, 0)
        let y = table.rect(ofRow: 0).maxY - 12
        try await click(NSPoint(x: 61, y: y), dragTo: NSPoint(x: 91, y: y))
        let dragged = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertFalse(dragged === editor)
        XCTAssertGreaterThan(dragged.selectedRange().length, 0)
        try await click(NSPoint(x: 45, y: table.rect(ofRow: 1).midY))
        XCTAssertTrue(window.firstResponder === editor, "Hosted message")
        try await click(NSPoint(x: table.bounds.maxX - 48, y: table.rect(ofRow: 1).midY))
        XCTAssertTrue(pressed)
        XCTAssertFalse(window.firstResponder === editor, "Button")
    }

    func testTypingIndicatorDoesNotIncreaseTranscriptInset() throws {
        let people: [MMUser] = try (1...3).map { index in
            try PresentationFixture.decode(PresentationFixture.person("id\(index)", "Long display name \(index)"))
        }
        func height(_ users: [MMUser]) -> CGFloat {
            NSHostingView(rootView: TypingIndicator(people: users).frame(width: 200)).fittingSize.height
        }
        let idle = height([])
        XCTAssertEqual(idle, 0)
        XCTAssertEqual(height([people[0]]), idle)
        XCTAssertEqual(height(people), idle)
    }

    func testSendGlidesOnceAndKeepsItsPositionThroughConfirmation() throws {
        let store = ChatStore()
        var posts = try (0..<20).map { try post($0) }
        var request = TranscriptPosition()
        let view = TranscriptTableView(frame: NSRect(x: 0, y: 0, width: 580, height: 360))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { view.detach(); window.close() }
        func update(queued: Bool = false, inset: CGFloat = 60) throws {
            let base = try model(posts, store: store, position: request)
            var items = base.items
            if queued {
                let entry = QueuedMessage(id: "draft", channelID: "dm", rootID: nil, text: "Outgoing", files: [], uploadedIDs: [])
                items.append(.queued(entry, post: entry.pendingPost(userID: "alex"), after: nil, store: store, sending: true))
            }
            let transcript = NativeTranscript(store: store, channel: base.channel, posts: posts, items: items,
                                              request: request, interacted: {}, viewport: { _ in })
            view.apply(transcript, environment: EnvironmentValues(), bottomInset: inset)
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        try update(inset: 82)
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        func entrance() -> CAAnimation? {
            table.rowView(atRow: 20, makeIfNecessary: false)?.layer?.animation(forKey: "messageEntrance")
        }
        request.reveal(.queued("draft"))
        try update(queued: true)
        XCTAssertEqual(scroll.exposedTranscriptBounds.maxY, table.rect(ofRow: 20).maxY, accuracy: 1)
        let first = entrance()
        let original = try XCTUnwrap(table.rowView(atRow: 20, makeIfNecessary: false))
        let originalBounds = scroll.exposedTranscriptBounds
        XCTAssertTrue(original.view(atColumn: 0) is NativeMessageCell)
        if !EnvironmentValues().accessibilityReduceMotion {
            XCTAssertNotNil(first)
            XCTAssertNotNil(scroll.contentView.layer?.animation(forKey: "sendGlide"))
        }
        var payload = PresentationFixture.post("server", "alex", "Outgoing", 20, in: "dm")
        payload["pending_post_id"] = "draft"
        posts.append(try PresentationFixture.decode(payload))
        try update()
        XCTAssertTrue(original === table.rowView(atRow: 20, makeIfNecessary: false))
        XCTAssertEqual(scroll.exposedTranscriptBounds, originalBounds, "Confirmation must not shift the transcript")
        XCTAssertEqual(entrance()?.beginTime, first?.beginTime, "Confirmation continues the same animation")
        XCTAssertEqual(scroll.exposedTranscriptBounds.maxY, table.rect(ofRow: 20).maxY, accuracy: 1)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        try update()
        XCTAssertNil(entrance())
        XCTAssertNil(scroll.contentView.layer?.animation(forKey: "sendGlide"))
        posts.append(try post(21))
        try update()
        XCTAssertNil(table.rowView(atRow: 21, makeIfNecessary: false)?.layer?.animation(forKey: "messageEntrance"))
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

    func testTranscriptScrollsBehindComposerAndKeepsTheLastRowExposed() async throws {
        let store = ChatStore()
        let posts = try (0..<40).map { try post($0) }
        var viewport: TranscriptViewportState?
        var transcript = try model(posts, store: store, position: TranscriptPosition()) { viewport = $0 }
        transcript.trackedPostIDs = ["p39"]
        func content(_ height: CGFloat) -> some View {
            transcript.transcriptHoverViewport(native: true)
                .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: height) }
        }
        let controller = NSHostingController(rootView: content(60))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 600, height: 400))
        window.orderFront(nil)
        defer { window.close() }
        func layout() async throws {
            try await Task.sleep(for: .milliseconds(100))
            controller.view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        try await layout()
        func find(_ view: NSView) -> TranscriptTableView? {
            if let table = view as? TranscriptTableView { return table }
            return view.subviews.lazy.compactMap(find).first
        }
        let view = try XCTUnwrap(find(controller.view))
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        let clip = scroll.contentView
        let last = table.rect(ofRow: posts.count - 1)
        XCTAssertEqual(clip.bounds.height, controller.view.bounds.height, accuracy: 1)
        XCTAssertEqual(clip.bounds.maxY - last.maxY, 60, accuracy: 1)
        XCTAssertEqual(viewport?.visibleTrackedIDs, ["p39"])
        controller.rootView = content(135)
        try await layout()
        XCTAssertEqual(clip.bounds.maxY - last.maxY, 135, accuracy: 1)
        clip.scroll(to: NSPoint(x: 0, y: last.maxY - clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        try await layout()
        XCTAssertEqual(viewport?.atBottom, false)
        XCTAssertEqual(viewport?.nearBottom, false)
        XCTAssertEqual(viewport?.visibleTrackedIDs, [], "A reply under the composer must stay unread")

        let top = table.rect(ofRow: 12).minY + 7
        clip.scroll(to: NSPoint(x: 0, y: top))
        scroll.reflectScrolledClipView(clip)
        controller.rootView = content(60)
        try await layout()
        XCTAssertEqual(clip.bounds.minY, top, accuracy: 1)
        XCTAssertEqual(clip.bounds.height, controller.view.bounds.height, accuracy: 1)
        let covered = NSPoint(x: 100, y: clip.bounds.maxY - 30)
        XCTAssertGreaterThanOrEqual(table.row(at: covered), 0)
        XCTAssertNil(view.hitTest(clip.convert(covered, to: view.superview)))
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
        posts[1] = posts[1].settingReaction("heart", userID: "me", added: true)
        try update()
        XCTAssertFalse(cell(1) is NativeMessageCell, "The first reaction must expose the pill row")
        XCTAssertTrue(cell(0) === first)
        posts[1] = posts[1].settingReaction("heart", userID: "me", added: false)
        try update()
        XCTAssertTrue(cell(1) is NativeMessageCell, "Removing the last reaction restores the native row")
        try update(saved: ["p1"])
        XCTAssertFalse(cell(1) is NativeMessageCell)
        posts[2] = try post(2, text: "Plain text again")
        try update()
        XCTAssertTrue(cell(0) === first)
        XCTAssertTrue(cell(1) is NativeMessageCell)
        XCTAssertTrue(cell(2) is NativeMessageCell)
    }
}
