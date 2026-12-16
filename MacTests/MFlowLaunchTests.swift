import AppKit
import SwiftUI
import XCTest
@testable import MFlow

final class MFlowLaunchTests: XCTestCase {
    func testTranslocatedBundle() {
        for root in ["/private/var", "/var"] {
            let path = "\(root)/folders/xy/example/T/AppTranslocation/\(UUID().uuidString)/d/MFlow.app"
            XCTAssertTrue(MFlowLaunch.isTranslocated(URL(filePath: path)))
        }
    }

    func testOrdinaryLaunchLocations() {
        for path in [
            "/Applications/MFlow.app",
            "/Users/me/Downloads/MFlow.app",
            "/Users/me/Library/Developer/Xcode/DerivedData/MFlow/Build/Products/Debug/MFlow.app",
            "/private/var/folders/xy/example/T/Release/MFlow.app",
            "/tmp/AppTranslocation/Build/d/MFlow.app",
        ] {
            XCTAssertFalse(MFlowLaunch.isTranslocated(URL(filePath: path)), path)
        }
    }
}

@MainActor
final class WorkspaceWindowTests: XCTestCase {
    func testPlacementKeepsVisibleFramesAndRecoversDisconnectedDisplays() {
        let primary = CGRect(x: 0, y: 40, width: 1400, height: 900)
        let second = CGRect(x: -1700, y: -100, width: 1700, height: 1200)
        let placement = WorkspaceWindows.Placement(route: .channel("dm"), frame: CGRect(x: -1400, y: 80, width: 800, height: 700))
        XCTAssertEqual(placement.fitted(to: [primary, second]), placement.frame)
        XCTAssertEqual(placement.fitted(to: [primary]), CGRect(x: 0, y: 80, width: 800, height: 700))
        let oversized = WorkspaceWindows.Placement(route: nil, frame: CGRect(x: -500, y: -300, width: 2000, height: 1500))
        XCTAssertEqual(oversized.fitted(to: [primary]), primary)
    }

    func testRestoringAFileWindowOpensTheMessageWithoutPreviewingAgain() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = WorkspaceWindows(defaults: defaults)
        let route = JumpRoute.file(channelID: "channel", postID: "post", fileID: "file")
        let original = NSWindow(contentViewController: NSHostingController(rootView:
            Color.clear.background { WorkspaceWindowAnchor(session: first, route: route) }))
        original.isReleasedWhenClosed = false
        defer { original.close() }
        let screen = try XCTUnwrap(NSScreen.screens.first?.visibleFrame)
        original.setFrame(CGRect(x: screen.minX + 20, y: screen.minY + 20, width: 510, height: 460), display: true)
        original.contentView?.layoutSubtreeIfNeeded()
        first.save(account: "one")

        let next = WorkspaceWindows(defaults: defaults)
        let placed = expectation(description: "Restored message")
        var restored: NSWindow?
        defer { restored?.close() }
        next.restore(account: "one") {
            let view = Color.clear.background {
                WorkspaceWindowAnchor(session: next) { destination in
                    XCTAssertEqual(destination, .message(channelID: "channel", postID: "post"))
                    placed.fulfill()
                }
            }
            restored = NSWindow(contentViewController: NSHostingController(rootView: view))
            restored?.isReleasedWhenClosed = false
            restored?.contentView?.layoutSubtreeIfNeeded()
        }
        await fulfillment(of: [placed], timeout: 2)
        XCTAssertEqual(restored?.frame, original.frame)
    }

    func testRelaunchRestoresOpenWindowsOnceForTheSameAccount() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bounds = try XCTUnwrap(NSScreen.screens.first?.visibleFrame)
        var windows: [NSWindow] = []
        defer { for window in windows { window.close() } }
        func attach(_ session: WorkspaceWindows, main: Bool = false, route: JumpRoute? = nil, offset: CGFloat = 0) -> WorkspaceWindows.Anchor {
            let frame = CGRect(x: bounds.minX + offset, y: bounds.minY + offset, width: 350, height: 300)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            windows.append(window)
            let anchor = WorkspaceWindows.Anchor(session: session, main: main, route: route)
            window.contentView = anchor
            return anchor
        }
        let session = WorkspaceWindows(defaults: defaults)
        let main = attach(session, main: true, offset: 10)
        let first = attach(session, route: .channel("old"), offset: 20)
        let thread = JumpRoute.thread(channelID: "dm", rootID: "root")
        first.route = thread
        let second = attach(session, route: thread, offset: 30)
        let closed = attach(session, route: .saved)
        closed.window?.close()
        _ = attach(session) // A blank jump palette has no destination.
        session.save(account: "one")
        WorkspaceWindows(defaults: defaults).restore(account: "other") { XCTFail("Wrong account") }
        let next = WorkspaceWindows(defaults: defaults)
        let restoredMain = attach(next, main: true)
        var restored: [WorkspaceWindows.Anchor] = []
        let ready = expectation(description: "Popouts placed")
        ready.expectedFulfillmentCount = 2
        next.restore(account: "one") {
            let anchor = attach(next)
            anchor.ready = { route in
                XCTAssertEqual(route, thread)
                ready.fulfill()
            }
            restored.append(anchor)
        }
        next.restore(account: "one") { XCTFail("Second startup") }
        XCTAssertEqual(restored.count, 2)
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertEqual(restoredMain.window?.frame, main.window?.frame)
        XCTAssertEqual(restored.compactMap { $0.window?.frame.minX }.sorted(), [first, second].compactMap { $0.window?.frame.minX }.sorted())
        next.clear()
        WorkspaceWindows(defaults: defaults).restore(account: "one") { XCTFail("Restored after sign-out") }
    }
}
