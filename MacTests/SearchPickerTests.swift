import AppKit
import SwiftUI
import XCTest
@testable import MFlow

@MainActor
final class SearchPickerTests: XCTestCase {
    func testNamesAliasesAndTeams() {
        let choices = [
            PickerChoice(id: "", title: "Anyone"),
            PickerChoice(id: "a", title: "Zoë Rossi", detail: "@zrossi", aliases: "Zee"),
            PickerChoice(id: "b", title: "Tracking", detail: "Analysis", aliases: "#track-perf"),
            PickerChoice(id: "c", title: "Tracking", detail: "Software")
        ]
        XCTAssertEqual(PickerChoice.matching("  ", in: choices).map(\.id), ["", "a", "b", "c"])
        XCTAssertEqual(PickerChoice.matching("zoe @ZR", in: choices).map(\.id), ["a"])
        XCTAssertEqual(PickerChoice.matching("Zee", in: choices).map(\.id), ["a"])
        XCTAssertEqual(PickerChoice.matching("ana #track", in: choices).map(\.id), ["b"])
        XCTAssertEqual(PickerChoice.matching("tracking", in: choices).map(\.id), ["b", "c"])
        XCTAssertTrue(PickerChoice.matching("unmatched", in: choices).isEmpty)
    }

    func testSearchPopoverKeyboardSelectionDoesNotSend() async throws {
        var picked: String?
        var sent = false
        let view = ZStack {
            SearchPicker(label: "In", prompt: "Find a conversation", value: "All conversations", selection: "", choices: {
                [PickerChoice(id: "", title: "All conversations"),
                 PickerChoice(id: "a", title: "Tracking", detail: "Analysis"),
                 PickerChoice(id: "b", title: "Tracking", detail: "Software")]
            }) { picked = $0 }
            Button("Send") { sent = true }.keyboardShortcut(.defaultAction).offset(y: 40)
        }.frame(width: 360, height: 140)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 360, height: 140))
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        let content = try XCTUnwrap(window.contentView)
        let point = content.convert(NSPoint(x: content.bounds.midX, y: content.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.postEvent(event, atStart: false)
        }
        for _ in 0..<60 where window.childWindows?.first?.firstResponder as? NSTextView == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let popover = try XCTUnwrap(window.childWindows?.first)
        let editor = try XCTUnwrap(popover.firstResponder as? NSTextView)
        editor.insertText("track", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(100))
        func key(_ code: UInt16, _ characters: String) throws {
            popover.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: popover.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        try key(125, "\u{F701}")
        try await Task.sleep(for: .milliseconds(100))
        try key(36, "\r")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(picked, "b")
        XCTAssertFalse(sent)
        XCTAssertFalse(popover.isVisible)
    }
}
