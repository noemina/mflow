import AppKit
import MFlowCore
import SwiftUI
import XCTest
@testable import MFlow

@MainActor
final class MessageLinkTests: XCTestCase {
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

    func testSelectableTextHoversAndActivatesTheLinkInItsWindow() async throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let me = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"lina"}"#.utf8))
        let sam = try decoder.decode(MMUser.self, from: Data(#"{"id":"sam","username":"sam"}"#.utf8))
        let channels = try decoder.decode([MMChannel].self, from: Data(#"""
            [{"id":"otherdocs","team_id":"another","name":"docs","display_name":"Docs","type":"O","last_post_at":1000},
             {"id":"ourdocs","team_id":"physics","name":"docs","display_name":"Docs","type":"O","last_post_at":1000},
             {"id":"chat","team_id":"","name":"me__sam","display_name":"Sam","type":"D","last_post_at":1000}]
            """#.utf8))
        let store = ChatStore()
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture")
        store.apply(WorkspaceSnapshot(user: me, channels: channels, users: [sam.id: sam]), client: client)
        var opened: [JumpRoute] = []
        let view = MessageText(source: "See ~docs or @sam here")
            .textSelection(.enabled)
            .environment(\.messageTeamID, "physics")
            .messageReferenceNavigation(store: store) { opened.append($0) }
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
