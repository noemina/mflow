import AppKit
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

@MainActor
final class ComposerCompletionTests: XCTestCase {
    func testTokensFollowCaretAndRespectLiteralText() throws {
        let text = "👋 ask (@alison), then #gene and ~physics"
        let fragment = (text as NSString).range(of: "@al")
        let token = try XCTUnwrap(ComposerToken(text, selection: NSRange(location: NSMaxRange(fragment), length: 0)))
        XCTAssertEqual(token.query, "al")
        let (replacement, range) = try XCTUnwrap(token.insertion(of: "alex", into: text))
        XCTAssertEqual((text as NSString).replacingCharacters(in: range, with: replacement), "👋 ask (@alex), then #gene and ~physics")
        for literal in ["mail@example", "https://host/#slug", "`literal @sam", "```swift\n#test", "~~~\n#test", "\\~escaped"] {
            XCTAssertNil(ComposerToken(literal, selection: NSRange(location: (literal as NSString).length, length: 0)), literal)
        }
        for content in ["`code` @", "```\nliteral\n```\n~", "(#"] {
            let token = try XCTUnwrap(ComposerToken(content, selection: NSRange(location: (content as NSString).length, length: 0)))
            XCTAssertEqual(token.query, "")
        }
        XCTAssertNil(ComposerToken(text, selection: fragment))
    }

    func testInboxAndChannelEditorsKeepFocusAndCompleteWithKeyboard() async throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let me = try decoder.decode(MMUser.self, from: Data(#"{"id":"u","username":"alice","first_name":"Alice"}"#.utf8))
        func channel(_ name: String, team: String) throws -> MMChannel {
            let fields: [String: Any] = ["id": team + name, "team_id": team, "name": name, "display_name": name,
                                         "type": "O", "last_post_at": 1000]
            return try decoder.decode(MMChannel.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let selected = try channel("general", team: "physics")
        let store = ChatStore()
        let client = try MattermostClient(server: URL(string: "https://completion-tests.invalid")!, token: "fixture")
        store.apply(WorkspaceSnapshot(user: me, channels: [selected, try channel("archive", team: "physics"),
                                                           try channel("algebra", team: "another")]), client: client)

        var submits = 0
        let text = Binding(get: { store.draftText(in: selected.id) }, set: { store.setDraftText($0, in: selected.id) })
        let roots: [AnyView] = [
            AnyView(ChannelComposer(store: store, key: selected.id, channelID: selected.id, rootID: nil, placeholder: "Message",
                                    text: text, isSending: false, send: { submits += 1 })),
            AnyView(InboxReplyField(text: text, store: store, channelID: selected.id, placeholder: "Reply", focusRequest: nil,
                                    onBegin: {}, onEnd: {}, escape: {}, editLast: {}, submit: { _ in submits += 1 }))
        ]
        for root in roots {
            store.setDraftText("", in: selected.id)
            let window = NSWindow(contentViewController: NSHostingController(rootView: root))
            window.setContentSize(.init(width: 600, height: 180))
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(80))
            func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
                if let wanted = view as? T { return wanted }
                for child in view.subviews { if let found = find(type, in: child) { return found } }
                return nil
            }
            let content = try XCTUnwrap(window.contentView)
            let field = find(InboxReplyField.Field.self, in: content)
            if let field { XCTAssertTrue(window.makeFirstResponder(field)) }
            let editor = try XCTUnwrap(field?.currentEditor() as? CompletingTextView ?? find(CompletingTextView.self, in: content))
            XCTAssertTrue(window.makeFirstResponder(editor))
            func key(_ characters: String, code: UInt16) {
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: .zero, windowNumber: window.windowNumber, context: nil,
                                            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
                window.sendEvent(event)
            }
            editor.insertText("#", replacementRange: editor.selectedRange())
            XCTAssertFalse(window.childWindows?.isEmpty ?? true)
            XCTAssertTrue(window.firstResponder === editor)
            key("\u{f701}", code: 125)
            key("\t", code: 48)
            XCTAssertEqual(text.wrappedValue, "#general ", "Down and Tab choose the second channel in the current team")
            editor.insertText("~ar", replacementRange: editor.selectedRange())
            key("\r", code: 36)
            XCTAssertEqual(text.wrappedValue, "#general ~archive ")
            editor.insertText("@", replacementRange: editor.selectedRange())
            key("\r", code: 36)
            XCTAssertEqual(text.wrappedValue, "#general ~archive @alice ")
            editor.insertText("#", replacementRange: editor.selectedRange())
            key("\u{1b}", code: 53)
            XCTAssertTrue(window.childWindows?.isEmpty ?? true)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertTrue(text.wrappedValue.hasSuffix("#"))
            XCTAssertEqual(submits, 0)
            editor.insertText("ge", replacementRange: editor.selectedRange())
            let popup = try XCTUnwrap(window.childWindows?.first { $0.isVisible && $0.accessibilityLabel() == "Suggested channels" })
            let list = try XCTUnwrap(popup.contentView)
            list.layoutSubtreeIfNeeded()
            popup.displayIfNeeded()
            let point = list.convert(NSPoint(x: list.bounds.midX, y: list.bounds.midY), to: nil)
            func click(_ type: NSEvent.EventType, at location: NSPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: popup.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            popup.sendEvent(try click(.leftMouseDown, at: point))
            popup.sendEvent(try click(.leftMouseDragged, at: .zero))
            popup.sendEvent(try click(.leftMouseUp, at: .zero))
            XCTAssertTrue(text.wrappedValue.hasSuffix("#ge"))
            popup.sendEvent(try click(.leftMouseDown, at: point))
            popup.sendEvent(try click(.leftMouseUp, at: point))
            XCTAssertTrue(text.wrappedValue.hasSuffix("#general "), "\(field == nil ? "Channel" : "Inbox") editor: \(text.wrappedValue)")
            XCTAssertTrue(window.firstResponder === editor)
        }
    }
}
