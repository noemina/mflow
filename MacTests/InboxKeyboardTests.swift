import AppKit
import SwiftUI
import XCTest
import MFlowCore
@testable import MFlow

final class InboxKeyboardTests: XCTestCase {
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
        store.inbox.sendReply = { text, channel, root in
            sent = (text, channel)
            return MMPost(pendingID: "queued", channelID: channel, userID: "me", message: text, rootID: root, createdAt: .now)
        }
        var opened: String?
        let controller = NSHostingController(rootView: InboxView(store: store, openChannel: { opened = $0 }, openThread: { _ in }))
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(.init(width: 920, height: 620))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        func press(_ text: String, _ code: UInt16, modifiers: NSEvent.ModifierFlags = [], in target: NSWindow? = nil) {
            let recipient = target ?? window
            let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: recipient.windowNumber, context: nil, characters: text,
                                 charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
            if !modifiers.contains(.command) || !recipient.performKeyEquivalent(with: e) { recipient.sendEvent(e) }
        }
        press("j", 38)
        try await Task.sleep(for: .milliseconds(90))
        press("\u{f703}", 124)
        XCTAssertEqual(opened, "bravo", "Default focus should receive J without a preceding click")
        var secondaryOpened: String?
        let second = NSWindow(contentViewController: NSHostingController(rootView: InboxView(
            store: store, openChannel: { secondaryOpened = $0 }, openThread: { _ in }, receivesExternalFocus: false)))
        second.setContentSize(.init(width: 740, height: 520))
        second.isReleasedWhenClosed = false
        second.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(150))
        press("\u{f703}", 124, in: second)
        XCTAssertEqual(secondaryOpened, "alpha", "The second Inbox starts with its own selection")
        second.close()
        window.makeKeyAndOrderFront(nil)
        press("k", 40)
        try await Task.sleep(for: .milliseconds(60))
        press("\u{f703}", 124)
        XCTAssertEqual(opened, "alpha")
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
        XCTAssertEqual(opened, "alpha")
    }
}
