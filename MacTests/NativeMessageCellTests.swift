import AppKit
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

@MainActor
final class NativeMessageCellTests: XCTestCase {
    func testEmojiOnlyMessages() {
        for text in ["💪", "🇨🇭👍🏽", " 👩‍💻 ❤️ 1️⃣ ", ":wave:💪:custom:"] {
            XCTAssertTrue(MessageInline.isEmojiOnly(text) { ["wave", "custom"].contains($0) }, text)
        }
        for text in ["", "  ", "123", "#", "©", "hi 👋", "👋!", "💪💪💪💪", ":unknown:", "`💪`"] {
            XCTAssertFalse(MessageInline.isEmojiOnly(text), text)
        }
    }

    func testNativeEmojiSizing() throws {
        let store = ChatStore()
        let cell = NativeMessageCell(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        func size(_ text: String) throws -> CGFloat {
            cell.bind(post: try post(text), grouped: true, store: store, environment: EnvironmentValues(), files: { [] }, sizeChanged: {})
            let field = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextField }.first(where: \.isSelectable))
            return try XCTUnwrap(field.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont).pointSize
        }
        XCTAssertEqual(try size("💪💪💪"), MessageInline.largeEmojiSize)
        XCTAssertEqual(try size("💪💪💪💪"), NSFont.systemFontSize)
        XCTAssertEqual(try size("Hello 💪"), NSFont.systemFontSize)
    }

    func testCodeFencesKeepLanguageAndLiteralContent() {
        let message = """
        ```` JS title=example
          const x = "<tag>";
        ```
        ````swift
        ````
        ~~~
        plain
        ~~~
        ```unknown
        unfinished
        """
        XCTAssertEqual(ChannelMarkdown.blocks(message), [
            .code("  const x = \"<tag>\";\n```\n````swift", language: "js"),
            .code("plain", language: nil),
            .code("unfinished", language: "unknown"),
        ])
    }

    private func post(_ text: String, files: [[String: Any]] = []) throws -> MMPost {
        try PresentationFixture.decode(PresentationFixture.post("post", "alex", text, 1, files: files))
    }

    func testRoutingPreservesRichTextAndAttachmentBehavior() throws {
        let image = PresentationFixture.file("plot", "plot.png")
        for text in ["Hello 👋", "**strong** and *italic*", "`@alex :wave:`", "- first\n- second",
                     "https://example.org", "[site](https://example.org)", "first\n\nsecond"] {
            XCTAssertTrue(NativeMessageCell.supports(try post(text)), text)
        }
        XCTAssertTrue(NativeMessageCell.supports(try post("", files: [image])))
        XCTAssertTrue(NativeMessageCell.supports(try post("Caption", files: [image])))

        for text in ["@alex", "~team", "[channel](mflow://channel/team)", ":wave:", "$x + y$",
                     "> Quote", "# Title", "---", "```\ncode\n```"] {
            XCTAssertFalse(NativeMessageCell.supports(try post(text)), text)
        }
        XCTAssertFalse(NativeMessageCell.supports(try post("File", files: [PresentationFixture.file("doc", "doc.pdf")])))
        XCTAssertFalse(NativeMessageCell.supports(try post("", files: [image, PresentationFixture.file("b", "b.png")])))
        var unresolved = PresentationFixture.post("post", "alex", "Caption", 1)
        unresolved["file_ids"] = ["in-flight"]
        XCTAssertFalse(NativeMessageCell.supports(try PresentationFixture.decode(unresolved)))
    }

    func testNativeParagraphsRetainWebLinkTargetsAndSpacing() throws {
        let cell = NativeMessageCell(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        let message = try post("See [the report](https://example.org/report)\n\nNext paragraph")
        cell.bind(post: message, grouped: true, store: ChatStore(), environment: EnvironmentValues(), files: { [] }, sizeChanged: {})
        let field = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextField }.first(where: \.isSelectable))
        let value = field.attributedStringValue
        XCTAssertEqual(value.string, "See the report\nNext paragraph")
        let url = value.attribute(.link, at: 4, effectiveRange: nil) as? URL
        XCTAssertEqual(url?.absoluteString, "https://example.org/report")
        let style = value.attribute(.paragraphStyle, at: value.length - 1, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style?.paragraphSpacingBefore, 5)
    }

    func testNativeLinkHoverTracksWrappedGlyphsAndLeavesTheFieldSelectable() throws {
        let store = ChatStore()
        let post = try post("See [report documentation tomorrow](https://example.org) END")
        func size(_ width: CGFloat) -> NSSize {
            NSSize(width: width, height: NativeMessageCell.height(post: post, grouped: true, store: store, width: width))
        }
        let cell = NativeMessageCell(frame: NSRect(origin: .zero, size: size(190)))
        let window = NSWindow(contentRect: cell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = cell
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        cell.bind(post: post, grouped: true, store: store, environment: EnvironmentValues(), files: { [] }, sizeChanged: {})
        cell.updateVisibility(active: true)
        cell.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextField }.first(where: \.isSelectable))
        func tracker() -> MessageLinkTrackingView? {
            cell.subviews.compactMap { $0 as? MessageLinkTrackingView }.first { $0.mode == .inline }
        }
        XCTAssertNil(tracker())
        cell.setHovered(true)
        let links = try XCTUnwrap(tracker())
        let first = try XCTUnwrap(links.regions.first?.rect)
        let last = try XCTUnwrap(links.regions.last?.rect)
        for rect in [first, last] {
            let point = links.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            let copy = try XCTUnwrap(field.menu(for: event)?.item(withTitle: String(localized: "Copy Link")))
            XCTAssertEqual((copy.representedObject as? URL)?.absoluteString, "https://example.org")
        }
        XCTAssertGreaterThan(last.minY, first.minY)
        XCTAssertGreaterThan(first.minX, 12)
        XCTAssertLessThan(first.maxX, field.bounds.width - 20)
        XCTAssertLessThan(last.maxX, field.bounds.width - 12)
        func move(x: CGFloat, y: CGFloat) throws {
            let point = links.convert(NSPoint(x: x, y: y), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 0, pressure: 0))
            links.cursorUpdate(with: event)
        }
        try move(x: 6, y: first.midY)
        XCTAssertNil(links.hoveredURL)
        try move(x: field.bounds.width - 10, y: first.midY)
        XCTAssertNil(links.hoveredURL)
        try move(x: first.midX, y: first.midY)
        XCTAssertEqual(NSCursor.current, .pointingHand)
        XCTAssertEqual(links.hoveredURL?.absoluteString, "https://example.org")
        // Hovering the first line should underline the continuation as well.
        func underlineVisible() throws -> Bool {
            let line = NSRect(x: last.midX - 2, y: last.maxY - 1, width: 4, height: 1).integral
            let bitmap = try XCTUnwrap(links.bitmapImageRepForCachingDisplay(in: line))
            links.cacheDisplay(in: line, to: bitmap)
            return (bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 0)?.alphaComponent ?? 0) > 0
        }
        XCTAssertTrue(try underlineVisible())
        let target = links.convert(NSPoint(x: first.midX, y: first.midY), to: cell)
        XCTAssertNil(links.hitTest(target))
        XCTAssertTrue(field.hitTest(target) === field)
        try move(x: last.midX, y: last.midY)
        XCTAssertEqual(links.hoveredURL?.absoluteString, "https://example.org")
        try move(x: last.maxX + 6, y: last.midY)
        XCTAssertNil(links.hoveredURL)
        XCTAssertFalse(try underlineVisible())

        window.setContentSize(size(600))
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(tracker()?.regions.count, 1)
        cell.setHovered(false)
        XCTAssertNil(tracker())
        cell.setHovered(true)
        cell.prepareForReuse()
        XCTAssertNil(tracker())
    }

    func testScrollingUsesTheSameGlyphPositionsAsLiveControls() throws {
        let store = ChatStore()
        let text = "Here's a **long** message with a link to [the report](https://example.org).\n\nThe next paragraph wraps as well."
        let post = try post(text)
        let width: CGFloat = 330
        let height = NativeMessageCell.height(post: post, grouped: false, store: store, width: width)
        let cell = NativeMessageCell(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let window = NSWindow(contentRect: cell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = cell
        window.orderFront(nil)
        defer { window.close() }
        cell.deferControls()
        cell.bind(post: post, grouped: false, store: store, environment: EnvironmentValues(), files: { [] }, sizeChanged: {})
        cell.updateVisibility(active: true)
        func capture(_ rect: NSRect) throws -> NSBitmapImageRep {
            cell.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let image = try XCTUnwrap(cell.bitmapImageRepForCachingDisplay(in: rect))
            cell.cacheDisplay(in: rect, to: image)
            return image
        }
        let moving = try capture(cell.bounds)
        XCTAssertTrue(cell.controlsDeferred)
        cell.installControls()
        XCTAssertFalse(cell.controlsDeferred)
        let live = try capture(cell.bounds)
        guard live.pixelsWide == moving.pixelsWide, live.pixelsHigh == moving.pixelsHigh,
              !live.isPlanar, !moving.isPlanar, live.bitsPerPixel == 32, moving.bitsPerPixel == 32 else {
            return XCTFail("Expected matching 32-bit display captures")
        }

        // A transparent button is still the hit target. Check the name actually
        // contains ink, since an empty label in both images would also match.
        let author = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSButton }.first)
        let name = try capture(author.frame)
        let ink = (0..<name.pixelsHigh).contains { y in
            (0..<name.pixelsWide).contains { x in (name.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 }
        }
        XCTAssertTrue(ink)
        // Allow small antialiasing differences, but catch a shift of the glyphs.
        let first = try XCTUnwrap(moving.bitmapData)
        let second = try XCTUnwrap(live.bitmapData)
        var changed = 0
        for y in 0..<live.pixelsHigh {
            for x in 0..<(live.pixelsWide * 4) {
                if abs(Int(first[y * moving.bytesPerRow + x]) - Int(second[y * live.bytesPerRow + x])) > 32 { changed += 1 }
            }
        }
        XCTAssertLessThan(changed, 300)
    }

    func testHeightTracksWrappingGroupingAndImageAspectRatio() throws {
        let store = ChatStore()
        let paragraph = try post(String(repeating: "A line with several words. ", count: 12))
        let wide = NativeMessageCell.height(post: paragraph, grouped: false, store: store, width: 700)
        XCTAssertGreaterThan(NativeMessageCell.height(post: paragraph, grouped: false, store: store, width: 320), wide)
        XCTAssertLessThan(NativeMessageCell.height(post: paragraph, grouped: true, store: store, width: 700), wide)

        var image = PresentationFixture.file("wide", "wide.png")
        image["width"] = 800
        image["height"] = 400
        let imagePost = try post("", files: [image])
        XCTAssertEqual(NativeMessageCell.height(post: imagePost, grouped: true, store: store, width: 700), 254)
        XCTAssertEqual(NativeMessageCell.height(post: imagePost, grouped: true, store: store, width: 475), 204)
    }

    func testStatusTooltipIsSeparateFromAuthorHover() throws {
        let store = ChatStore()
        let user: MMUser = try PresentationFixture.decode([
            "id": "alex", "username": "alex", "props": ["customStatus": #"{"emoji":"coffee","text":"On break"}"#]
        ] as [String: Any])
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture")
        store.apply(WorkspaceSnapshot(user: user), client: client)
        let cell = NativeMessageCell(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        let message = try post("Hello")
        cell.bind(post: message, grouped: false, store: store, environment: EnvironmentValues(), files: { [] }, sizeChanged: {})
        cell.updateVisibility(active: true)
        cell.layoutSubtreeIfNeeded()
        let author = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSButton }.first)
        let badge = try XCTUnwrap(cell.subviews.first { $0.toolTip == "☕ On break" })
        XCTAssertNil(author.toolTip)
        XCTAssertFalse(badge.isHidden)
        XCTAssertGreaterThan(badge.frame.width, 0)
        XCTAssertFalse(cell.subviews.compactMap { $0 as? MessageLinkTrackingView }.contains { $0.frame.intersects(badge.frame) })
        cell.bind(post: message, grouped: true, store: store, environment: EnvironmentValues(), files: { [] }, sizeChanged: {})
        XCTAssertNil(badge.superview)
        cell.reset()
    }

    func testRecyclingDropsLinksAndPreviewAndKeepsTextSelectable() throws {
        let store = ChatStore()
        let cell = NativeMessageCell(frame: NSRect(x: 0, y: 0, width: 600, height: 440))
        let photo = try post("**Caption**", files: [PresentationFixture.file("plot", "plot.png")])
        cell.bind(post: photo, grouped: false, store: store, environment: EnvironmentValues(), files: { [] }, sizeChanged: {})
        cell.updateVisibility(active: true)
        cell.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextField }.first(where: \.isSelectable))
        XCTAssertEqual(text.stringValue, "Caption")
        let image = try XCTUnwrap(cell.subviews.compactMap { $0 as? TranscriptImageView }.first)
        XCTAssertFalse(image.isHidden)
        XCTAssertLessThan(text.frame.maxY, image.frame.minY)
        let trackers = cell.subviews.compactMap { $0 as? MessageLinkTrackingView }
        XCTAssertEqual(trackers.flatMap(\.regions).map(\.url), Array(repeating: MessageReference.author("alex").url, count: 2))
        cell.updateVisibility(active: false)
        XCTAssertTrue(trackers.flatMap(\.regions).isEmpty)

        cell.prepareForReuse()
        cell.bind(post: try post("Next"), grouped: true, store: store, environment: EnvironmentValues(), files: { [] }, sizeChanged: {})
        cell.updateVisibility(active: true)
        cell.layoutSubtreeIfNeeded()
        XCTAssertTrue(trackers.allSatisfy { $0.regions.isEmpty && $0.isHidden })
        XCTAssertTrue(image.isHidden)
        XCTAssertEqual(text.stringValue, "Next")
        cell.reset()
    }
}
