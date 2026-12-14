#if MFLOW_TRANSCRIPT_BENCHMARK
import AppKit
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

/// A deliberately noninteractive control for the anonymized scroll replay.
/// Pay for all text and image rendering before either timed pass. While scrolling
/// the only children of the document are immutable, display-scale image tiles.
@MainActor
final class StaticScrollDocument {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    private final class Tile: NSView {
        let image: CGImage
        init(frame: NSRect, image: CGImage) {
            self.image = image
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            layer?.contents = image
        }
        required init?(coder: NSCoder) { nil }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() { layer?.contents = image }
    }

    private let store: ChatStore
    private let posts: [MMPost]
    private let grouped: [Bool]
    private let scroll = NSScrollView()
    private let document = Document()
    private var rows = [NSRect]()
    private(set) var preparedBytes = 0
    private(set) var preparedImages = 0

    init(store: ChatStore, posts: [MMPost]) {
        self.store = store
        self.posts = posts
        grouped = posts.indices.map { $0 > 0 && posts[$0].groups(with: posts[$0 - 1]) }
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = document
    }

    private func layout() {
        let width = floor(scroll.contentSize.width)
        guard width > 100, scroll.contentSize.height > 0, preparedBytes == 0 else { return }
        if document.frame.width != width {
            var y: CGFloat = 0
            rows = posts.indices.map { index in
                let height = NativeMessageCell.height(post: posts[index], grouped: grouped[index], store: store, width: width)
                defer { y += height }
                return NSRect(x: 0, y: y, width: width, height: height)
            }
            document.frame.size = NSSize(width: width, height: y + 8)
        }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, document.bounds.height - scroll.contentSize.height)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func prepare() async throws {
        let window = try XCTUnwrap(scroll.window)
        let container = try XCTUnwrap(scroll.superview)
        layout()
        XCTAssertEqual(rows.count, posts.count)
        for (index, post) in posts.enumerated() {
            XCTAssertTrue(NativeMessageCell.supports(post), "Unsupported static replay row \(index)")
        }
        let width = document.bounds.width
        let scale = window.backingScaleFactor
        var previews = [String: CGImage]()
        for file in posts.flatMap(\.files) {
            try Task.checkCancellation()
            let acquired = await store.attachments.acquireVisibleThumbnail(file, allowOriginal: false, preferPreview: true)
            let lease = try XCTUnwrap(acquired)
            defer { lease.release() }
            let size = TranscriptImageView.size(file: file, store: store.attachments, availableWidth: width - 75)
            let image = await AttachmentRenderer.shared.image(lease.url, pdf: false, pixelWidth: Int(ceil(size.width * scale)))
            previews[file.id] = try XCTUnwrap(image)
        }
        XCTAssertEqual(width, document.bounds.width, "Window changed size while preparing the control")
        preparedImages = previews.count

        // Attach the temporary canvas to the same window for the correct
        // appearance and backing scale. It never survives into a timed pass.
        var y: CGFloat = 0
        while y < document.bounds.height {
            let tile = NSRect(x: 0, y: y, width: width, height: min(768, document.bounds.height - y))
            let image = try autoreleasepool { try rasterize(tile, in: container, previews: previews) }
            document.addSubview(Tile(frame: tile, image: image))
            preparedBytes += image.bytesPerRow * image.height
            y = tile.maxY
        }
    }

    private func rasterize(_ tile: NSRect, in container: NSView, previews: [String: CGImage]) throws -> CGImage {
        let canvas = Document(frame: NSRect(origin: .zero, size: tile.size))
        container.addSubview(canvas)
        defer { canvas.removeFromSuperview() }
        for index in rows.indices where rows[index].intersects(tile) {
            let post = posts[index]
            let cell = NativeMessageCell(frame: rows[index].offsetBy(dx: 0, dy: -tile.minY))
            cell.bind(post: post, grouped: grouped[index], store: store, environment: EnvironmentValues(),
                      files: { [] }, sizeChanged: {})
            canvas.addSubview(cell)
            cell.layoutSubtreeIfNeeded()
            guard let file = post.files.first else { continue }
            let preview = try XCTUnwrap(cell.subviews.compactMap { $0 as? TranscriptImageView }.first)
            // Use the cell's computed frame without depending on live visibility
            // tracking or waiting for an in-window image request during drawing.
            let picture = NSImageView(frame: preview.frame)
            picture.image = NSImage(cgImage: try XCTUnwrap(previews[file.id]), size: preview.frame.size)
            preview.isHidden = true
            cell.addSubview(picture)
        }
        let bitmap = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.cgImage)
    }

    struct Pane: NSViewRepresentable {
        let controller: StaticScrollDocument
        final class Container: NSView {
            var controller: StaticScrollDocument?
            override func layout() {
                super.layout()
                guard let controller else { return }
                controller.scroll.frame = bounds
                controller.layout()
            }
        }
        func makeNSView(context: Context) -> Container {
            let view = Container()
            view.controller = controller
            view.addSubview(controller.scroll)
            return view
        }
        func updateNSView(_ view: Container, context: Context) {}
    }
}
#endif
