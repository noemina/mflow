import AppKit
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

@MainActor
final class NativeMessageCellTests: XCTestCase {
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
