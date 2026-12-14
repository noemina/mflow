#if MFLOW_TRANSCRIPT_BENCHMARK
import AppKit
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

/// Immutable replay control. Keep every production cell alive, but give previews
/// the same visibility-dependent transfer and cache lifetime as the table.
@MainActor
final class EagerScrollDocument: NSView {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    private let store: ChatStore
    private let posts: [MMPost]
    private let grouped: [Bool]
    private let scroll = NSScrollView()
    private let document = Document()
    private var cells: [NativeMessageCell] = []
    private var images: [NativeMessageCell] = []
    private var previousClip = NSRect.zero
    private weak var hover: TranscriptHoverRegion?
    private weak var hovered: NativeMessageCell?
    private var sizing = false
    private var heightsDirty = true

    init(store: ChatStore, posts: [MMPost]) {
        self.store = store
        self.posts = posts
        grouped = posts.indices.map { $0 > 0 && posts[$0].groups(with: posts[$0 - 1]) }
        super.init(frame: .zero)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = document
        addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    required init?(coder: NSCoder) { nil }

    private func populate(_ environment: EnvironmentValues, avatars: AvatarStore?) {
        guard cells.isEmpty else { return }
        var environment = environment
        environment.transcriptReplacement = nil // The replacement closure retains this controller.
        hover = environment.transcriptHoverRegion
        hover?.pointerChanged = { [weak self] point in
            guard let self else { return }
            let next = point.flatMap { p in
                let local = document.convert(p, from: nil)
                return cells.first { $0.frame.contains(local) }
            }
            guard next !== hovered else { return }
            hovered?.messageActions.setHovered(false)
            hovered = next
            next?.messageActions.setHovered(true)
        }
        for (i, post) in posts.enumerated() {
            XCTAssertTrue(NativeMessageCell.supports(post), "Unsupported eager replay row \(i)")
            let cell = NativeMessageCell(frame: .zero)
            cell.wantsLayer = true
            cell.bind(post: post, grouped: grouped[i], store: store, avatars: avatars, environment: environment,
                      files: { [weak self] in self?.posts.flatMap(\.files) ?? [] },
                      sizeChanged: { [weak self] in
                          self?.heightsDirty = true
                          self?.needsLayout = true
                      })
            if let channel = store.channel(withID: post.channelID) {
                cell.messageActions.bind(post: post, channel: channel, grouped: grouped[i],
                                         store: store, environment: environment, openThread: nil)
            }
            document.addSubview(cell)
            cells.append(cell)
            if !post.files.isEmpty { images.append(cell) }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard !sizing, !cells.isEmpty, bounds.width > 100, bounds.height > 0,
              heightsDirty || bounds != scroll.frame || floor(scroll.contentSize.width) != document.frame.width else { return }
        sizing = true
        heightsDirty = false
        let clip = scroll.contentView
        let distance = max(0, document.bounds.height - clip.bounds.maxY)
        scroll.frame = bounds
        let width = floor(scroll.contentSize.width)
        var y: CGFloat = 0
        for (i, cell) in cells.enumerated() {
            let height = NativeMessageCell.height(post: posts[i], grouped: grouped[i], store: store, width: width)
            cell.frame = NSRect(x: 0, y: y, width: width, height: height)
            y += height
        }
        document.frame.size = NSSize(width: width, height: y + 8)
        clip.scroll(to: NSPoint(x: 0, y: max(0, document.bounds.height - clip.bounds.height - distance)))
        scroll.reflectScrolledClipView(clip)
        for cell in cells { cell.updateVisibility(active: true) }
        previousClip = clip.bounds
        sizing = false
    }

    @objc private func scrolled() {
        guard !sizing else { return }
        hover?.didScroll()
        let clip = scroll.contentView.bounds
        for cell in images where cell.frame.intersects(clip) || cell.frame.intersects(previousClip) {
            cell.updateVisibility(active: true)
        }
        previousClip = clip
    }

    struct Pane: NSViewRepresentable {
        let controller: EagerScrollDocument
        @Environment(AvatarStore.self) private var avatars: AvatarStore?

        func makeNSView(context: Context) -> EagerScrollDocument {
            controller.populate(context.environment, avatars: avatars)
            return controller
        }

        func updateNSView(_ view: EagerScrollDocument, context: Context) {}
    }
}
#endif
