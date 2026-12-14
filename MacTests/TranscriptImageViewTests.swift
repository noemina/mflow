import AppKit
import XCTest
@testable import MFlow
@testable import MFlowCore

@MainActor
final class TranscriptImageViewTests: XCTestCase {
    private let photo = MMFile(id: "photo", name: "photo.png", size: 68, mimeType: "image/png", fileExtension: "png")
    private let portrait = MMFile(id: "tall", name: "portrait.png", size: 120, mimeType: "image/png", fileExtension: "png",
                                  width: 400, height: 800)

    func testGeometryBeforePreviewAndAfterInspection() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let disk = WorkspaceDisk(root: root.appending(component: "workspaces"))
        let store = AttachmentStore(cacheRoot: root.appending(component: "cache"), supportRoot: root.appending(component: "support"))
        store.useWorkspaceDisk(disk)
        store.configure(client: nil, accountID: "me")
        defer {
            store.configure(client: nil, accountID: nil)
            try? disk.remove("me")
            try? FileManager.default.removeItem(at: root)
        }

        XCTAssertEqual(TranscriptImageView.size(file: photo, store: store, availableWidth: 320), CGSize(width: 320, height: 240))
        XCTAssertEqual(TranscriptImageView.size(file: photo, store: store, availableWidth: 800), CGSize(width: 500, height: 375))
        XCTAssertEqual(TranscriptImageView.size(file: portrait, store: store, availableWidth: 320), CGSize(width: 250, height: 500))

        let view = TranscriptImageView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { view.reset() }
        var changes = 0
        view.bind(file: photo, store: store, state: nil, owner: nil, files: { [] }, sizeChanged: { changes += 1 })
        let source = root.appending(component: "photo.png")
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
        try XCTUnwrap(Data(base64Encoded: png)).write(to: source)
        try await store.importLocal(source, as: photo)
        for _ in 0..<100 where changes == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(TranscriptImageView.size(file: photo, store: store, availableWidth: 320), CGSize(width: 320, height: 320))

        let imageView = try XCTUnwrap(view.subviews.compactMap { $0 as? NSImageView }.first)
        XCTAssertNil(imageView.image, "Measuring an offscreen image must not load its raster")
        view.setVisible(true)
        for _ in 0..<100 where imageView.imageScaling == .scaleProportionallyDown { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(imageView.image)
        XCTAssertEqual(imageView.imageScaling, .scaleProportionallyUpOrDown)
        view.setVisible(false)
        XCTAssertNil(imageView.image)
        view.setVisible(true)
        XCTAssertNotNil(imageView.image)
        XCTAssertEqual(imageView.imageScaling, .scaleProportionallyUpOrDown, "A cached preview should draw in the first frame")
        view.reset()
        XCTAssertNil(imageView.image)
    }

    func testHoverStopsAtComposerEvenWithinOneImage() throws {
        let store = AttachmentStore()
        let state = AttachmentWindowState()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 60, right: 0)
        let view = TranscriptImageView(frame: scroll.bounds)
        scroll.documentView = view
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scroll
        view.bind(file: photo, store: store, state: state, owner: nil, files: { [photo] in [photo] }, sizeChanged: {})
        view.setVisible(true)
        defer { view.reset() }
        func move(to y: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 10, y: y), modifierFlags: [],
                                                        timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: 1, clickCount: 0, pressure: 0))
            view.mouseMoved(with: event)
        }
        try move(to: 90)
        XCTAssertEqual(state.hoveredID, photo.id)
        try move(to: 30)
        XCTAssertNil(state.hoveredID)
        try move(to: 90)
        XCTAssertEqual(state.hoveredID, photo.id)
    }

    func testSelectionPreviewAndReuseBelongToTheBoundWindow() throws {
        let store = AttachmentStore()
        let state = AttachmentWindowState()
        let owner = UUID()
        let context = [portrait, photo]
        let view = TranscriptImageView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        store.bind(state, to: window)
        view.bind(file: photo, store: store, state: state, owner: owner, files: { context }, sizeChanged: {})
        XCTAssertEqual(state.previewSources.allObjects.map(\.fileID), [photo.id])
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 10, y: 10), modifierFlags: [],
                                              timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                              eventNumber: 1, clickCount: 1, pressure: 1))
        }
        func click() throws {
            state.mouseDown() // The window's preview responder normally records this first.
            view.mouseDown(with: try mouse(.leftMouseDown))
            view.mouseUp(with: try mouse(.leftMouseUp))
        }
        try click()
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertEqual(state.selectedID, photo.id)
        XCTAssertEqual(state.spaceOwner, owner)
        XCTAssertEqual(state.selectedFiles, context)
        try click()
        XCTAssertNil(state.selectedID)
        XCTAssertTrue(window.makeFirstResponder(view))
        XCTAssertEqual(state.selectedID, photo.id)
        let menu = try XCTUnwrap(view.menu(for: mouse(.rightMouseDown)))
        XCTAssertEqual(menu.items.map(\.title), ["Save As…", "Quick Look", "Open in Default App", "Copy as PNG", "Pin Image"])

        func key(_ code: UInt16, _ characters: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                       timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: characters, charactersIgnoringModifiers: characters,
                                                       isARepeat: false, keyCode: code))
            view.keyDown(with: event)
        }
        try key(49, " ")
        XCTAssertEqual(state.previewRequest?.file, photo)
        XCTAssertEqual(state.previewRequest?.files, context)
        try key(53, "\u{1b}")
        XCTAssertNil(state.selectedID)
        XCTAssertFalse(window.firstResponder === view)

        let next = AttachmentWindowState()
        store.bind(next, to: window)
        view.bind(file: portrait, store: store, state: next, owner: nil, files: { context }, sizeChanged: {})
        XCTAssertTrue(state.previewSources.allObjects.isEmpty)
        XCTAssertEqual(next.previewSources.allObjects.map(\.fileID), [portrait.id])
        XCTAssertTrue(view.accessibilityPerformPress())
        XCTAssertEqual(next.previewRequest?.file, portrait)
        XCTAssertEqual(state.previewRequest?.file, photo)
        view.reset()
        XCTAssertTrue(next.previewSources.allObjects.isEmpty)
        XCTAssertFalse(view.accessibilityPerformPress())
    }
}
