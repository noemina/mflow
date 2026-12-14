#if MFLOW_TRANSCRIPT_BENCHMARK
import AppKit
import SwiftUI
@testable import MFlow
@testable import MFlowCore

enum ScrollRenderer: String {
    case lazy, eager, hosted, native, production
    case empty, liveDocument, tiles, liveTable, docked
    static let comparison: [Self] = [.lazy, .eager, .hosted, .native, .production]
}

/// All table variants use the same viewport, posts, height cache and reuse policy.
@MainActor
final class ScrollTable: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let renderer: ScrollRenderer
    private let store: ChatStore
    private let posts: [MMPost]
    private let grouped: [Bool]
    private let table = NSTableView()
    private let column = NSTableColumn(identifier: .init("message"))
    private let scroll = NSScrollView()
    private var width: CGFloat = 0
    private var heights = [Int: CGFloat]()
    private var sizingHost: NSHostingView<HostedMessage>?
    private(set) var reused = 0
    private(set) var created = 0
    private(set) var shown = Set<String>()

    init(renderer: ScrollRenderer, store: ChatStore, posts: [MMPost]) {
        self.renderer = renderer
        self.store = store
        self.posts = posts
        grouped = posts.indices.map { $0 > 0 && posts[$0].groups(with: posts[$0 - 1]) }
        super.init()
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.usesAutomaticRowHeights = false
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    private struct HostedMessage: View {
        let post: MMPost
        let grouped: Bool
        let posts: [MMPost]
        let store: ChatStore
        let width: CGFloat

        var body: some View {
            ChannelMessageRow(post: post, channel: store.channel(withID: post.channelID)!,
                              context: posts, store: store, grouped: grouped)
                .id(post.id)
                .environment(store.emoji)
                .padding(.horizontal, 8)
                .frame(width: width)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // NSHostingView has no enclosing SwiftUI ScrollView. Acquire a display lease
    // when AppKit exposes the image. The normal row observes and renders its URL.
    private final class HostedCell: NSTableCellView {
        var host: NSHostingView<HostedMessage>?
        var loading: Task<Void, Never>?
        var lease: AttachmentOriginalLease?

        func hidePreview() {
            loading?.cancel()
            loading = nil
            lease = nil
        }

        override func prepareForReuse() {
            hidePreview()
            super.prepareForReuse()
        }
    }

    private func message(_ row: Int) -> HostedMessage {
        HostedMessage(post: posts[row], grouped: grouped[row], posts: posts, store: store, width: width)
    }

    private func layout() {
        let current = floor(scroll.contentSize.width)
        guard current > 100, current != width, scroll.contentSize.height > 0 else { return }
        width = current
        column.width = width
        heights.removeAll()
        table.delegate = self
        table.dataSource = self
        table.reloadData()
        table.scrollRowToVisible(posts.count - 1)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { posts.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if let height = heights[row] { return height }
        let height: CGFloat
        if renderer == .empty {
            height = NativeMessageCell.height(post: posts[row], grouped: grouped[row], store: store, width: width)
        } else if renderer == .native {
            height = NativeScrollCell.height(for: posts[row], width: width, grouped: grouped[row])
        } else {
            let view = message(row)
            let host = sizingHost ?? NSHostingView(rootView: view)
            sizingHost = host
            host.rootView = view
            height = ceil(host.fittingSize.height)
        }
        heights[row] = height
        return height
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = column.identifier
        let candidate = tableView.makeView(withIdentifier: id, owner: self)
        if candidate == nil { created += 1 } else { reused += 1 }
        if renderer == .empty {
            let cell = candidate ?? NSTableCellView(frame: .zero)
            cell.identifier = id
            return cell
        }
        if renderer == .native {
            let cell = candidate as? NativeScrollCell ?? NativeScrollCell(frame: .zero)
            cell.identifier = id
            cell.bind(posts[row], store: store, grouped: grouped[row])
            return cell
        }
        let cell = candidate as? HostedCell ?? HostedCell(frame: .zero)
        cell.identifier = id
        if let host = cell.host {
            host.rootView = message(row)
        } else {
            let host = NSHostingView(rootView: message(row))
            host.sizingOptions = []
            host.frame = cell.bounds
            host.autoresizingMask = [.width, .height]
            cell.addSubview(host)
            cell.host = host
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        update(rowView, row: row)
    }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? NativeScrollCell)?.setVisible(false)
        (rowView.view(atColumn: 0) as? HostedCell)?.hidePreview()
    }

    @objc private func boundsChanged(_ notification: Notification) { refreshVisibility() }

    func refreshVisibility() {
        guard renderer != .empty else { return }
        table.enumerateAvailableRowViews { view, row in self.update(view, row: row) }
    }

    private func update(_ view: NSTableRowView, row: Int) {
        guard posts.indices.contains(row), let file = posts[row].files.first else { return }
        if let cell = view.view(atColumn: 0) as? NativeScrollCell {
            cell.setVisible(cell.previewRect.intersects(cell.visibleRect))
            if cell.showsPreview, let id = cell.postID { shown.insert(id) }
        } else if let cell = view.view(atColumn: 0) as? HostedCell {
            let height = min(500, min(width - 75, 500) / (file.imageAspectRatio ?? 4 / 3))
            let bottom = cell.bounds.height - (grouped[row] ? 2 : 4)
            let rect = NSRect(x: 0, y: cell.isFlipped ? bottom - height : cell.bounds.height - bottom,
                              width: width, height: height)
            guard rect.intersects(cell.visibleRect) else { cell.hidePreview(); return }
            guard cell.loading == nil else { return }
            cell.loading = Task { [weak cell, attachments = store.attachments] in
                let lease = await attachments.acquireVisibleThumbnail(file, allowOriginal: true, preferPreview: true)
                if !Task.isCancelled { cell?.lease = lease }
            }
        }
    }

    struct Pane: NSViewRepresentable {
        let controller: ScrollTable
        final class Container: NSView {
            var controller: ScrollTable?
            override func layout() {
                super.layout()
                guard let controller else { return }
                controller.scroll.frame = bounds
                controller.layout()
                controller.refreshVisibility()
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
