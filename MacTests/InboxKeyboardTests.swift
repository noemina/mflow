import AppKit
import SwiftUI
import XCTest
@testable import MFlowCore
@testable import MFlow

final class InboxKeyboardTests: XCTestCase {
    @MainActor
    private func press(_ text: String, _ code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        if !modifiers.contains(.command) || !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    }

    @MainActor
    func testUndoKeyboardRestoresFocusAfterMarkRead() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let me = try decoder.decode(MMUser.self, from: Data(#"{"id":"keyboardtest","username":"sam"}"#.utf8))
        let channels: [MMChannel] = try ["direct", "following"].map { id in
            let values: [String: Any] = ["id": id, "name": id, "display_name": id, "team_id": "team",
                                         "type": id == "direct" ? "D" : "O", "last_post_at": 9000, "total_msg_count": 14]
            return try decoder.decode(MMChannel.self, from: JSONSerialization.data(withJSONObject: values))
        }
        let store = ChatStore()
        await store.inbox.refresh(client: client, user: me, channels: channels)
        XCTAssertNil(store.inbox.errorMessage)
        XCTAssertEqual(store.inbox.items.map(\.id), ["direct", "following"])
        var opened: JumpRoute?
        let window = NSWindow(contentViewController: NSHostingController(rootView: InboxView(store: store, open: { opened = $0 })))
        window.setContentSize(.init(width: 960, height: 720))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        press("e", 14, in: window)
        for _ in 0..<100 where store.inbox.lastReadItem == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.inbox.lastReadItem?.id, "direct")
        press("z", 6, modifiers: .command, in: window)
        for _ in 0..<100 where store.inbox.lastReadItem != nil || store.inbox.busy { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(store.inbox.lastReadItem)
        try await Task.sleep(for: .milliseconds(150))
        press("\u{f703}", 124, in: window)
        XCTAssertEqual(opened, .message(channelID: "direct", postID: "p6000"))
    }

    @MainActor
    func testConfirmedReplyAppearsBesideIncomingMessagesInSelectedInboxPane() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let me = try decoder.decode(MMUser.self, from: Data(#"{"id":"self","username":"sam"}"#.utf8))
        let channel = try decoder.decode(MMChannel.self, from: Data(
            #"{"id":"following","team_id":"team","name":"following","display_name":"Following","type":"O","last_post_at":9000,"total_msg_count":14}"#.utf8))
        let store = ChatStore()
        store.apply(WorkspaceSnapshot(user: me, channels: [channel]), client: client)
        await store.inbox.refresh(client: client, user: me, channels: [channel])
        store.inbox.sendReply = { text, channel, root, key, item in
            try await store.post(text: text, channelID: channel, rootID: root, stagingKey: key, unreadInboxItemID: item)
        }
        defer { store.inbox.sendReply = nil }
        let original = try XCTUnwrap(store.inbox.items.first)
        let unread = store.inbox.totalUnread
        let incoming = try XCTUnwrap(original.posts.first?.message)
        let window = NSWindow(contentViewController: NSHostingController(rootView: InboxView(store: store, open: { _ in })
            .environment(\.accessibilityEnabled, true)))
        window.setContentSize(.init(width: 960, height: 680))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        func descendants(_ view: NSView) -> [NSView] {
            guard !view.isHidden else { return [] }
            return [view] + view.subviews.flatMap(descendants)
        }
        func paneShows(_ text: String) -> Bool {
            content.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return descendants(content).contains { view in
                let value = view.accessibilityValue()
                return value as? String == text || (value as? NSAttributedString)?.string == text || view.accessibilityLabel() == text
            }
        }
        let ready = ContinuousClock.now + .seconds(3)
        while !paneShows(incoming), ContinuousClock.now < ready { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(paneShows(incoming))
        XCTAssertFalse(descendants(content).contains { $0 is InboxReplyField.Field })
        press("r", 15, in: window)
        try await Task.sleep(for: .milliseconds(100))
        let field = try XCTUnwrap(descendants(content).compactMap { $0 as? InboxReplyField.Field }.first)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("Received", replacementRange: editor.selectedRange())
        press("\r", 36, in: window)

        let deadline = ContinuousClock.now + .seconds(3)
        while !store.draftText(in: channel.id).isEmpty || !paneShows("Received") {
            if ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.actions }, ["posts", "set_unread"],
                       "Return sends the reply and restores the original unread boundary")
        XCTAssertTrue(store.draftText(in: channel.id).isEmpty)
        XCTAssertTrue(paneShows("Received"))
        XCTAssertTrue(paneShows(incoming))
        let selected = try XCTUnwrap(store.inbox.items.first { $0.id == original.id })
        XCTAssertEqual(selected.sentReplies?.map(\.id), ["sent"])
        XCTAssertEqual(selected.posts, original.posts)
        XCTAssertEqual(store.inbox.totalUnread, unread)
        XCTAssertNil(store.inbox.errorMessage)
    }

    @MainActor
    func testReplyTargetsSelectedThreadInSameDM() async throws {
        let store = ChatStore()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let channel = try decoder.decode(MMChannel.self, from: Data(
            #"{"id":"dm","team_id":"","name":"me__peer","display_name":"Peer","type":"D","last_post_at":1000}"#.utf8))
        var snapshot = InboxSnapshot()
        snapshot.userID = "me"
        for id in ["one", "two"] {
            let root = MMPost(pendingID: id, channelID: "dm", userID: "peer", message: id, rootID: nil, createdAt: .now)
            let post = MMPost(pendingID: "reply-" + id, channelID: "dm", userID: "peer", message: "Reply", rootID: id, createdAt: .now)
            snapshot.items.append(InboxItem(channel: channel, kind: .thread, posts: [post], root: root, omittedCount: 0))
        }
        store.inbox.restore(snapshot)
        let window = NSWindow(contentViewController: NSHostingController(rootView: InboxView(store: store, open: { _ in })))
        window.setContentSize(.init(width: 800, height: 680))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        press("j", 38, in: window)
        try await Task.sleep(for: .milliseconds(80))
        press("r", 15, in: window)
        let deadline = ContinuousClock.now + .seconds(2)
        while !(window.firstResponder is NSTextView), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(window.firstResponder is NSTextView)
        press("x", 7, in: window)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(store.draftText(in: "dm:two"), "x")
        XCTAssertEqual(store.draftText(in: "dm:one"), "")
        XCTAssertEqual(store.draftText(in: "dm"), "")
    }

    @MainActor
    func testInboxReceivesTriageKeysAndHonorsTextEntry() async throws {
        _ = NSApplication.shared
        let store = ChatStore()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        var snapshot = InboxSnapshot()
        snapshot.userID = "ui-test"
        for id in ["alpha", "bravo"] {
            let channel = try decoder.decode(MMChannel.self, from: JSONSerialization.data(withJSONObject:
                ["id": id, "team_id": "", "name": id, "display_name": id, "type": "D", "last_post_at": 1000]))
            let p = MMPost(pendingID: id, channelID: id, userID: "peer", message: id, rootID: nil, createdAt: Date(timeIntervalSince1970: 1))
            snapshot.items.append(InboxItem(channel: channel, kind: .direct, posts: [p], root: nil, omittedCount: 0))
        }
        store.inbox.restore(snapshot)
        var sent: (String, String)?
        store.inbox.sendReply = { text, channel, root, key, unreadItem in
            XCTAssertEqual(key, channel)
            XCTAssertNil(unreadItem)
            sent = (text, channel)
            return MMPost(pendingID: "queued", channelID: channel, userID: "me", message: text, rootID: root, createdAt: .now)
        }
        var opened: JumpRoute?
        let controller = NSHostingController(rootView: InboxView(store: store, open: { opened = $0 }))
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(.init(width: 920, height: 620))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        func press(_ text: String, _ code: UInt16, modifiers: NSEvent.ModifierFlags = [], in target: NSWindow? = nil) {
            self.press(text, code, modifiers: modifiers, in: target ?? window)
        }
        press("j", 38)
        try await Task.sleep(for: .milliseconds(90))
        press("\u{f703}", 124)
        XCTAssertEqual(opened, .message(channelID: "bravo", postID: "bravo"), "Default focus should receive J without a preceding click")
        var secondaryOpened: JumpRoute?
        let second = NSWindow(contentViewController: NSHostingController(rootView: InboxView(
            store: store, open: { secondaryOpened = $0 }, receivesExternalFocus: false)))
        second.setContentSize(.init(width: 740, height: 520))
        second.isReleasedWhenClosed = false
        second.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(150))
        press("\u{f703}", 124, in: second)
        XCTAssertEqual(secondaryOpened, .message(channelID: "alpha", postID: "alpha"), "The second Inbox starts with its own selection")
        second.close()
        window.makeKeyAndOrderFront(nil)
        press("k", 40)
        try await Task.sleep(for: .milliseconds(60))
        press("\u{f703}", 124)
        XCTAssertEqual(opened, .message(channelID: "alpha", postID: "alpha"))
        // Clicking a field makes it first responder before the delegate reports
        // textDidBeginEditing. The first typed triage key must reach that editor.
        func replyField(in view: NSView) -> InboxReplyField.Field? {
            if let field = view as? InboxReplyField.Field, !field.isHiddenOrHasHiddenAncestor { return field }
            return view.subviews.lazy.compactMap { replyField(in: $0) }.first
        }
        let content = try XCTUnwrap(window.contentView)
        XCTAssertNil(replyField(in: content))
        press("r", 15)
        try await Task.sleep(for: .milliseconds(100))
        let field = try XCTUnwrap(replyField(in: content))
        XCTAssertTrue(window.makeFirstResponder(field))
        press("k", 40)
        press("j", 38)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(store.draftText(in: "alpha"), "kj")
        store.setDraftText("", in: "alpha")
        press("\u{1b}", 53)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(replyField(in: content))
        press("r", 15)
        try await Task.sleep(for: .milliseconds(90))
        press("j", 38)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(store.draftText(in: "alpha"), "j", String(describing: window.firstResponder))
        press("\r", 36, modifiers: .command)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sent?.0, "j")
        XCTAssertEqual(sent?.1, "alpha")
        opened = nil
        press("\u{1b}", 53)
        try await Task.sleep(for: .milliseconds(60))
        press("\u{f703}", 124)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(opened, .message(channelID: "alpha", postID: "alpha"))
    }
}
