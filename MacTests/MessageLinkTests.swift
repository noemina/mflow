import AppKit
import MFlowCore
import SwiftUI
import XCTest
@testable import MFlow

@MainActor
final class MessageLinkTests: XCTestCase {
    func testCopyLinkPreservesDestinationAsTextAndURL() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = try XCTUnwrap(URL(string: "https://example.org/a%20b?q=1&v=2#section"))
        let surface = MessageLinkTrackingView(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
        let window = NSWindow(contentRect: surface.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = surface
        surface.regions = [.init(url: url, rect: surface.bounds)]
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: CGPoint(x: 60, y: 12),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        let item = try XCTUnwrap(surface.menu(for: event)?.item(withTitle: String(localized: "Copy Link")))
        let destination = try XCTUnwrap(item.representedObject as? URL)
        CopyLinkButton.copy(destination, to: board)
        XCTAssertEqual(board.string(forType: .string), url.absoluteString)
        XCTAssertEqual(board.string(forType: .URL), url.absoluteString)
    }

    func testReferenceBoundariesAndMarkdownLinks() throws {
        var text = try AttributedString(markdown: """
            Ask @jane.doe, @sam or @here about ~run-3 and #general. Skip #123 and `@code`.
            Visit [@label](https://example.org/path#fragment) or email sale@example.org.
            """, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        MessageInline.addLinks(to: &text)
        let links = text.runs.compactMap { run -> (String, URL)? in
            guard let link = run.link else { return nil }
            return (String(text[run.range].characters), link)
        }
        XCTAssertEqual(links.map(\.0), ["@jane.doe", "@sam", "~run-3", "#general", "@label", "sale@example.org"])
        XCTAssertEqual(links.compactMap { MessageReference(url: $0.1) },
                       [.person("jane.doe"), .person("sam"), .channel("run-3"), .channel("general")])
        XCTAssertEqual(links.suffix(2).map { $0.1.scheme }, ["https", "mailto"])
    }

    func testTranscriptLinksOnlyTrackTheExposedScrollArea() async throws {
        let barHeight: CGFloat = 56
        var viewport: TranscriptHoverRegion?
        let bar = NSView()
        let view = ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(0..<60) { index in
                    MessageText(source: "See ~docs for message \(index)").frame(height: 22)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background { HoverRegionReader { viewport = $0 } }
        }
        .transcriptHoverViewport()
        .safeAreaInset(edge: .bottom, spacing: 0) { HoverBarProbe(native: bar).frame(height: barHeight) }
        .ignoresSafeArea(.container, edges: .top)
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 480, height: 360),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.toolbar = NSToolbar(identifier: "TranscriptHoverTest")
        window.setContentSize(.init(width: 480, height: 360))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func descendants(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants(in: $0) } }
        let deadline = ContinuousClock.now + .seconds(2)
        while !descendants(in: controller.view).contains(where: { ($0 as? MessageLinkTrackingView)?.regions.isEmpty == false }),
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        let scroll = try XCTUnwrap(descendants(in: controller.view).compactMap { $0 as? NSScrollView }.first)
        let region = try XCTUnwrap(viewport)
        window.layoutIfNeeded()
        let windowBounds = controller.view.convert(controller.view.bounds, to: nil)
        func move(to y: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: CGPoint(x: windowBounds.midX, y: y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            // Check each boundary crossing before unrelated pointer events can change the hover state.
            NSApp.sendEvent(event)
        }
        try move(to: window.contentLayoutRect.midY)
        scroll.contentView.scroll(to: .init(x: 0, y: 300))
        scroll.reflectScrolledClipView(scroll.contentView)
        let scrollingDeadline = ContinuousClock.now + .seconds(1)
        while !region.scrolling, ContinuousClock.now < scrollingDeadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(region.scrolling)
        XCTAssertFalse(region.acceptsHover(duringScroll: false), "Direct clip movement should suppress message actions")
        XCTAssertTrue(region.acceptsHover(duringScroll: true), "Quick Look should keep tracking the pointer")
        let idleDeadline = ContinuousClock.now + .seconds(1)
        while region.scrolling, ContinuousClock.now < idleDeadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(region.acceptsHover(duringScroll: false), "Actions should resume without a mouse move")

        let bounds = window.contentLayoutRect
        let links = descendants(in: controller.view).compactMap { view -> (MessageLinkTrackingView, CGPoint)? in
            guard let link = view as? MessageLinkTrackingView, let rect = link.regions.first?.rect else { return nil }
            let local = CGPoint(x: rect.midX, y: rect.midY)
            guard link.visibleRect.contains(local) else { return nil }
            return (link, link.convert(local, to: nil))
        }
        func check(y: Range<CGFloat>, exposed: Bool) throws {
            let (link, point) = try XCTUnwrap(links.first { y.contains($0.1.y) },
                "The scrolled fixture needs a link in \(y); available \(links.map { $0.1.y }), content \(bounds), window \(windowBounds)")
            let move = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 0, pressure: 0))
            link.mouseMoved(with: move)
            XCTAssertEqual(link.hoveredURL != nil, exposed, "Hover at \(point)")
            let hit = link.hitTest(try XCTUnwrap(link.superview).convert(point, from: nil))
            XCTAssertEqual(hit === link, exposed, "Click at \(point)")
        }
        let barFrame = bar.convert(bar.bounds, to: nil)
        try move(to: bounds.maxY - 20)
        XCTAssertTrue(region.containsPointer, "The partially covered row receives hover below the titlebar")
        try move(to: (bounds.maxY + windowBounds.maxY) / 2)
        XCTAssertFalse(region.containsPointer, "Crossing the titlebar boundary must hide actions on the same row")
        try move(to: bounds.maxY - 20)
        XCTAssertTrue(region.containsPointer, "Returning to the exposed portion of the row restores actions")
        try check(y: barFrame.maxY..<(barFrame.maxY + barHeight), exposed: true)
        try check(y: bounds.maxY..<windowBounds.maxY, exposed: false)
        try check(y: barFrame.minY..<barFrame.maxY, exposed: false)
    }

    func testSelectableTextHoversAndActivatesTheLinkInItsWindow() async throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let me = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"lina"}"#.utf8))
        let sam = try decoder.decode(MMUser.self, from: Data(#"{"id":"sam","username":"sam"}"#.utf8))
        let channels = try decoder.decode([MMChannel].self, from: Data(#"""
            [{"id":"otherdocs","team_id":"another","name":"docs","display_name":"Docs","type":"O","last_post_at":1000},
             {"id":"ourdocs","team_id":"physics","teamSlug":"science","name":"docs","display_name":"Docs","type":"O","last_post_at":1000},
             {"id":"chat","team_id":"","name":"me__sam","display_name":"Sam","type":"D","last_post_at":1000}]
            """#.utf8))
        let store = ChatStore()
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture")
        store.apply(WorkspaceSnapshot(user: me, channels: channels, users: [sam.id: sam]), client: client)
        var opened: [JumpRoute] = []
        var windows: [JumpRoute] = []
        let view = MessageText(source: "See ~docs or @sam here")
            .textSelection(.enabled)
            .environment(\.messageTeamID, "physics")
            .messageReferenceNavigation(store: store, openInWindow: { windows.append($0) }) { opened.append($0) }
        let controller = NSHostingController(rootView: view.padding(20))
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(.init(width: 260, height: 100))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func tracker(in view: NSView) -> MessageLinkTrackingView? {
            if let tracker = view as? MessageLinkTrackingView, !tracker.regions.isEmpty { return tracker }
            return view.subviews.lazy.compactMap { tracker(in: $0) }.first
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while tracker(in: controller.view) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        let surface = try XCTUnwrap(tracker(in: controller.view))
        window.contentView?.layoutSubtreeIfNeeded()
        for (reference, expected) in [(MessageReference.channel("docs"), JumpRoute.channel("ourdocs")), (.person("sam"), .channel("chat"))] {
            let region = try XCTUnwrap(surface.regions.first { $0.url == reference.url })
            let point = surface.convert(CGPoint(x: region.rect.midX, y: region.rect.midY), to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
            }
            let menu = try XCTUnwrap(surface.menu(for: event(.rightMouseDown)))
            XCTAssertEqual(menu.items.first?.title, String(localized: "Open in New Window"))
            let copy = try XCTUnwrap(menu.item(withTitle: String(localized: "Copy Link")))
            let path = reference == .channel("docs") ? "channels/docs" : "direct/@sam"
            XCTAssertEqual((copy.representedObject as? URL)?.absoluteString, "https://workspace.invalid/science/" + path)
            menu.performActionForItem(at: 0)
            let menuDeadline = ContinuousClock.now + .seconds(2)
            while windows.last != expected, ContinuousClock.now < menuDeadline { try await Task.sleep(for: .milliseconds(15)) }
            XCTAssertEqual(windows.last, expected)
            XCTAssertNotEqual(opened.last, expected)
            surface.cursorUpdate(with: try event(.mouseMoved))
            XCTAssertEqual(surface.hoveredURL, region.url, "region \(region.rect), visible \(surface.visibleRect), bounds \(surface.bounds)")
            XCTAssertEqual(NSCursor.current, .pointingHand)
            NSApp.postEvent(try event(.leftMouseDown), atStart: false)
            NSApp.postEvent(try event(.leftMouseUp), atStart: false)
            let clickDeadline = ContinuousClock.now + .seconds(2)
            while opened.last != expected, ContinuousClock.now < clickDeadline { try await Task.sleep(for: .milliseconds(15)) }
            surface.mouseExited(with: try event(.mouseMoved))
            XCTAssertNil(surface.hoveredURL)
        }
        XCTAssertEqual(opened, [.channel("ourdocs"), .channel("chat")])
        XCTAssertNil(store.selectedID, "Following a link from this pane must not change another window's navigation")
    }
}

private struct HoverRegionReader: View {
    @Environment(\.transcriptHoverRegion) private var region
    let assign: (TranscriptHoverRegion?) -> Void
    var body: some View { Color.clear.onAppear { assign(region) } }
}

private struct HoverBarProbe: NSViewRepresentable {
    let native: NSView
    func makeNSView(context: Context) -> NSView { native }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension MessageLinkTests {
    func testBroadcastAudience() {
        XCTAssertEqual(BroadcastWarning.mention(in: "Heads up, **@channel**!"), "@channel")
        XCTAssertEqual(BroadcastWarning.mention(in: "@HERE."), "@here")
        XCTAssertEqual(BroadcastWarning.mention(in: "@here and @all"), "@all")
        XCTAssertNil(BroadcastWarning.mention(in: "me@here.org @all-staff @channel.name @here2"))
        XCTAssertNil(BroadcastWarning.mention(in: "`@channel` and [@here](https://example.org)\n\n```\n@all\n```"))
        XCTAssertNil(BroadcastWarning(mention: "@all", members: 5, timeZones: []))
        let warning = BroadcastWarning(mention: "@here", members: 6, timeZones: ["UTC", "", "Europe/Zurich", "UTC"])
        XCTAssertEqual(warning?.zones, 2)
        XCTAssertTrue(warning?.message.contains("online members") == true)
        XCTAssertNotNil(BroadcastWarning(mention: "@channel", members: nil, timeZones: nil))
    }

    func testProfileTimeZoneSelection() throws {
        func user(_ automatic: Bool, manual: String) throws -> MMUser {
            let json = #"""
            {"id":"sam","username":"sam","position":"Developer","timezone":{
              "useAutomaticTimezone":"\#(automatic)","automaticTimezone":"Europe/Zurich","manualTimezone":"\#(manual)"}}
            """#
            return try JSONDecoder().decode(MMUser.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try user(true, manual: "Asia/Tokyo").localTimeZone?.identifier, "Europe/Zurich")
        XCTAssertEqual(try user(false, manual: "Asia/Tokyo").localTimeZone?.identifier, "Asia/Tokyo")
        XCTAssertNil(try user(false, manual: "Unknown").localTimeZone)
        XCTAssertEqual(MessageReference(url: MessageReference.author("sam").url), .author("sam"))
    }
}

extension MessageLinkTests {
    func testHoverAndClickAuthorInsideThreadButton() async throws {
        try await checkThreadProfile(avatar: false)
    }

    func testAvatarHoverShowsProfileAndClickStillSelectsThread() async throws {
        try await checkThreadProfile(avatar: true)
    }

    private func checkThreadProfile(avatar: Bool) async throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let me = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"me"}"#.utf8))
        let sam = try decoder.decode(MMUser.self, from: Data(#"{"id":"other","username":"sam","timezone":{"automaticTimezone":"Asia/Tokyo"}}"#.utf8))
        let direct = try decoder.decode(MMChannel.self, from: Data(#"""
        {"id":"dm","team_id":"","name":"me__other","display_name":"Sam","type":"D","last_post_at":1000}
        """#.utf8))
        let store = ChatStore()
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture")
        store.apply(WorkspaceSnapshot(user: me, channels: [direct], users: [sam.id: sam]), client: client)
        var opened: [JumpRoute] = []
        var selected = false
        let row = Button { selected = true } label: {
            HStack {
                if avatar { WorkspaceAvatar(name: "Sam", id: "thread", size: 36, user: sam.id) }
                else { Text("Sam").authorLink(sam.id) }
                Text("Thread title")
            }.padding()
        }.buttonStyle(.plain).messageReferenceNavigation(store: store) { opened.append($0) }
        let window = NSWindow(contentViewController: NSHostingController(rootView: row))
        window.setContentSize(.init(width: 360, height: 140))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        func tracker(in view: NSView) -> MessageLinkTrackingView? {
            if let tracker = view as? MessageLinkTrackingView { return tracker }
            return view.subviews.lazy.compactMap { tracker(in: $0) }.first
        }
        let link = try XCTUnwrap(window.contentView.flatMap(tracker))
        let point = link.convert(CGPoint(x: link.bounds.midX, y: link.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        link.mouseMoved(with: try event(.mouseMoved))
        XCTAssertEqual(link.hoveredURL, MessageReference.author(sam.id).url, "bounds \(link.bounds), visible \(link.visibleRect), regions \(link.regions)")
        XCTAssertTrue(link.profileStore === store)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(window.childWindows?.contains { $0 is NSPanel && $0.ignoresMouseEvents } == true, "active \(NSApp.isActive) hovering \(String(describing: link.hoveredURL)) children \(String(describing: window.childWindows))")
        XCTAssertTrue(opened.isEmpty)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(try event(type), atStart: false)
        }
        link.mouseExited(with: try event(.mouseMoved))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(opened, avatar ? [] : [.channel("dm")])
        XCTAssertEqual(selected, avatar)
        XCTAssertFalse(window.childWindows?.contains { $0 is NSPanel && $0.ignoresMouseEvents } == true)
    }
}
