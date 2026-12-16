import AppKit
import MFlowCore
import SwiftUI

/// One-shot commands. Updating a message must not replay an old scroll request.
struct TranscriptPosition {
    private(set) var id: String?
    private(set) var anchor = UnitPoint.bottom
    private(set) var generation = 0
    private(set) var submission: ChatStore.Submission?

    mutating func reveal(_ submission: ChatStore.Submission) {
        bottom()
        self.submission = submission
    }

    mutating func scrollTo(id: String, anchor: UnitPoint) {
        submission = nil
        self.id = id
        self.anchor = anchor
        generation &+= 1
    }

    mutating func bottom() {
        submission = nil
        id = nil
        anchor = .bottom
        generation &+= 1
    }
}

struct TranscriptViewportState: Equatable {
    let atTop: Bool
    let atBottom: Bool
    let nearBottom: Bool
    var visibleTrackedIDs: Set<String> = []
}

extension NSScrollView {
    // The clip view draws under the composer. Only the exposed portion is
    // available for positioning, read receipts and pointer interaction.
    var exposedTranscriptBounds: NSRect {
        let clip = contentView
        return clip.bounds.divided(atDistance: contentInsets.bottom, from: clip.isFlipped ? .maxYEdge : .minYEdge).remainder
    }
}

/// Dividers have independent identities so adding one never replaces a message cell.
@MainActor
struct TranscriptItem: Identifiable {
    enum ID: Hashable {
        case older, day(String), unread(String), message(String), replies, queued(String), bottom, newer
    }
    let id: ID
    let post: MMPost?
    let grouped: Bool
    let candidate: Bool
    let content: () -> AnyView

    init<Content: View>(_ id: ID, post: MMPost? = nil, grouped: Bool = false, candidate: Bool = false,
                        @ViewBuilder content: @escaping () -> Content) {
        self.id = id
        self.post = post
        self.grouped = grouped
        self.candidate = candidate
        self.content = { AnyView(content()) }
    }

    var isQueued: Bool {
        if case .queued = id { return true }
        return false
    }

    func usesNativeCell(saved: Set<String>) -> Bool {
        guard candidate, let post, !post.isPinned, post.editedAt == nil, post.reactions.isEmpty,
              !saved.contains(post.id) else { return false }
        return NativeMessageCell.supports(post)
    }
}

struct NativeTranscript: View {
    let store: ChatStore
    let channel: MMChannel
    let posts: [MMPost]
    let items: [TranscriptItem]
    let request: TranscriptPosition
    var active = true
    var trackedPostIDs: Set<String> = []
    var openThread: ((String) -> Void)?
    let interacted: () -> Void
    let viewport: (TranscriptViewportState) -> Void

    var body: some View {
        // Only the scrolling surface extends under the glass composer. The
        // hover probe and jump buttons stay inside the readable area.
        GeometryReader { geometry in
            Surface(transcript: self, bottomInset: geometry.safeAreaInsets.bottom)
                .ignoresSafeArea(.container, edges: .bottom)
        }
    }

    #if MFLOW_TRANSCRIPT_BENCHMARK
    var docked: some View { Surface(transcript: self, bottomInset: 0) }
    #endif

    private struct Surface: NSViewRepresentable {
        @Environment(AvatarStore.self) private var avatars: AvatarStore?
        let transcript: NativeTranscript
        let bottomInset: CGFloat

        func makeNSView(context: Context) -> TranscriptTableView { TranscriptTableView(frame: .zero) }

        func updateNSView(_ view: TranscriptTableView, context: Context) {
            view.apply(transcript, environment: context.environment, avatars: avatars, bottomInset: bottomInset)
        }

        static func dismantleNSView(_ view: TranscriptTableView, coordinator: ()) {
            view.detach()
        }
    }
}

private struct HostedRow: View {
    let item: TranscriptItem
    let width: CGFloat
    let environment: EnvironmentValues
    var measured: ((CGFloat) -> Void)?

    var body: some View {
        item.content().id(item.id)
            .environment(\.inTranscriptTable, true)
            .environment(\.self, environment)
            .padding(.horizontal, 8)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { measured?($0) }
    }
}

private final class HostedTranscriptCell: NSTableCellView {
    var host: NSHostingView<HostedRow>?

    func bind(_ content: HostedRow) {
        if let host {
            host.rootView = content
        } else {
            let host = NSHostingView(rootView: content)
            host.sizingOptions = []
            host.frame = bounds
            host.autoresizingMask = [.width, .height]
            addSubview(host)
            self.host = host
        }
    }
}

final class TranscriptTableView: NSView, NSTableViewDelegate, NSTableViewDataSource {
    private typealias ID = TranscriptItem.ID
    private struct RowKey: Hashable {
        let id: ID
        let native: Bool
    }
    private struct Anchor {
        let id: ID
        let offset: CGFloat
        let origin: CGFloat
    }

    private final class MessageTable: NSTableView {
        weak var composer: ComposerFocus?

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            composer?.focus(after: event, in: self)
        }
    }

    private let scroll = NSScrollView()
    private let table = MessageTable()
    private let column = NSTableColumn(identifier: .init("message"))
    private var model: NativeTranscript!
    private var environment = EnvironmentValues()
    private weak var avatars: AvatarStore?
    private var keys: [RowKey] = []
    private var width: CGFloat = 0
    private var heights: [ID: CGFloat] = [:]
    private var sizingHost: NSHostingView<HostedRow>?
    private var appliedGeneration: Int?
    private var lastViewport: TranscriptViewportState?
    private var updating = false
    private weak var hovered: NativeMessageCell?
    private weak var enteringRow: NSTableRowView?
    private var pendingEntrance: (id: String, start: CFTimeInterval)?
    private static let entranceDuration = 0.24

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.usesAutomaticRowHeights = false
        table.backgroundColor = .clear
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(startedScrolling),
                                               name: NSScrollView.willStartLiveScrollNotification, object: scroll)
    }

    required init?(coder: NSCoder) { nil }

    func detach() {
        cancelEntrance()
        environment.transcriptHoverRegion?.pointerChanged = nil
        environment.transcriptHoverRegion?.didStopScrolling = nil
        table.delegate = nil
        table.dataSource = nil
        model = nil
    }

    func apply(_ next: NativeTranscript, environment: EnvironmentValues, avatars: AvatarStore? = nil, bottomInset: CGFloat = 0) {
        let previous = model
        let anchor = currentAnchor()
        let oldOrigin = scroll.exposedTranscriptBounds.minY
        updating = true
        if self.environment.transcriptHoverRegion !== environment.transcriptHoverRegion {
            self.environment.transcriptHoverRegion?.pointerChanged = nil
            self.environment.transcriptHoverRegion?.didStopScrolling = nil
        }
        self.environment = environment
        table.composer = environment.composerFocus
        let insetChanged = scroll.contentInsets.bottom != bottomInset
        if insetChanged {
            scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
        }
        let avatarStoreChanged = self.avatars !== avatars
        self.avatars = avatars
        environment.transcriptHoverRegion?.pointerChanged = { [weak self] in self?.hover(at: $0) }
        environment.transcriptHoverRegion?.didStopScrolling = { [weak self] in self?.installControls() }
        model = next
        let saved = environment.postActions?.savedIDs ?? []
        let oldKeys = keys
        keys = next.items.map { RowKey(id: $0.id, native: $0.usesNativeCell(saved: saved)) }
        isHidden = !next.active
        if !next.active { cancelEntrance(); hover(at: nil); lastViewport = nil }
        guard width > 0, let previous else {
            updating = false
            needsLayout = true
            return
        }

        let structural = oldKeys != keys
        let oldItems = structural ? Dictionary(uniqueKeysWithValues: previous.items.map { ($0.id, $0) }) : [:]
        var changed = IndexSet()
        for (row, item) in next.items.enumerated() {
            guard let old = structural ? oldItems[item.id] : previous.items[row] else { continue }
            if old.post != item.post || old.grouped != item.grouped || (structural && item.post?.isMembershipNotice == true) {
                changed.insert(row)
            }
        }
        if structural {
            let retained = Set(keys).intersection(oldKeys)
            let retainedIDs = Set(retained.map(\.id))
            heights = heights.filter { retainedIDs.contains($0.key) }
        }
        for row in changed { heights[next.items[row].id] = nil }

        withoutAnimation {
            if structural {
                // Rebind an acknowledged message in place so AppKit keeps the row's
                // presentation layer and the selection throughout its entrance.
                var before = oldKeys
                for row in keys.indices where oldKeys.indices.contains(row) {
                    guard case .queued(let id) = oldKeys[row].id, case .message = keys[row].id,
                          oldKeys[row].native == keys[row].native, next.items[row].post?.pendingPostID == id else { continue }
                    before[row] = keys[row]
                    changed.insert(row)
                }
                let diff = keys.difference(from: before)
                var removed = IndexSet(), inserted = IndexSet()
                for change in diff {
                    switch change {
                    case .remove(let index, _, _): removed.insert(index)
                    case .insert(let index, _, _): inserted.insert(index)
                    }
                }
                table.beginUpdates()
                table.removeRows(at: removed, withAnimation: [])
                table.insertRows(at: inserted, withAnimation: [])
                table.endUpdates()
            }
            if !changed.isEmpty { table.noteHeightOfRows(withIndexesChanged: changed) }
        }
        table.enumerateAvailableRowViews { view, row in
            guard self.keys.indices.contains(row), let cell = view.view(atColumn: 0) as? NSView else { return }
            self.configure(cell, row: row, bindMessage: changed.contains(row) || previous.active != next.active || avatarStoreChanged)
        }
        // A refresh of the surrounding screen must not interrupt momentum or
        // clamp the elastic offset when the document hasn't changed.
        if insetChanged || structural || !changed.isEmpty || next.request.generation != appliedGeneration {
            finishUpdate(anchor: anchor, oldOrigin: oldOrigin)
        } else {
            updating = false
            if next.active != previous.active || next.trackedPostIDs != previous.trackedPostIDs { refreshViewport() }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if scroll.contentInsets.bottom > 0, convert(point, from: superview).y < scroll.contentInsets.bottom { return nil }
        return super.hitTest(point)
    }

    override func layout() {
        super.layout()
        guard model != nil, !updating, width == 0 || scroll.frame != bounds || floor(scroll.contentSize.width) != width else { return }
        let anchor = currentAnchor()
        updating = true
        scroll.frame = bounds
        let current = floor(scroll.contentSize.width)
        guard current > 75, scroll.contentSize.height > 0 else { updating = false; return }
        if current != width {
            let initial = width == 0
            width = current
            column.width = width
            heights.removeAll(keepingCapacity: true)
            if initial {
                table.delegate = self
                table.dataSource = self
                table.reloadData()
            } else {
                withoutAnimation { table.noteHeightOfRows(withIndexesChanged: IndexSet(keys.indices)) }
                table.enumerateAvailableRowViews { view, row in
                    if let cell = view.view(atColumn: 0) as? HostedTranscriptCell {
                        self.configure(cell, row: row, bindMessage: false)
                    }
                }
            }
        }
        finishUpdate(anchor: anchor)
    }

    private func withoutAnimation(_ change: () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            change()
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { keys.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let key = keys[row]
        if let height = heights[key.id] { return height }
        let item = model.items[row]
        let height: CGFloat
        if key.native, let post = item.post {
            height = NativeMessageCell.height(post: post, grouped: item.grouped, store: model.store, width: width)
        } else {
            let content = HostedRow(item: item, width: width, environment: environment)
            let host = sizingHost ?? NSHostingView(rootView: content)
            sizingHost = host
            host.rootView = content
            height = max(1, ceil(host.fittingSize.height))
        }
        heights[item.id] = height
        return height
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let native = keys[row].native
        let id = NSUserInterfaceItemIdentifier(native ? "paragraph" : "hosted")
        let cell = table.makeView(withIdentifier: id, owner: self) ??
            (native ? NativeMessageCell(frame: .zero) : HostedTranscriptCell(frame: .zero))
        cell.identifier = id
        if let message = cell as? NativeMessageCell, canDeferControls { message.deferControls() }
        configure(cell, row: row, bindMessage: true)
        return cell
    }

    private var canDeferControls: Bool {
        #if MFLOW_TRANSCRIPT_BENCHMARK
        if environment.benchmarkLiveControls { return false }
        #endif
        return environment.transcriptHoverRegion?.scrolling == true &&
            !environment.accessibilityEnabled && !NSWorkspace.shared.isVoiceOverEnabled
    }

    private func installControls() {
        table.enumerateAvailableRowViews { view, _ in
            (view.view(atColumn: 0) as? NativeMessageCell)?.installControls()
        }
    }

    private func configure(_ cell: NSView, row: Int, bindMessage: Bool) {
        let item = model.items[row]
        let id = item.id
        let measuredWidth = width
        if let native = cell as? NativeMessageCell, let post = item.post {
            if native.controlsDeferred && !canDeferControls { native.installControls() }
            if bindMessage {
                native.bind(post: post, grouped: item.grouped, sending: item.isQueued, store: model.store, avatars: avatars, environment: environment,
                            files: { [weak self] in
                                guard let model = self?.model else { return [] }
                                return model.posts.flatMap { model.store.attachments.files(for: $0) }
                            }, sizeChanged: { [weak self] in self?.resize(id, height: nil) })
                // Inspection can finish in another window while this row is
                // offscreen and has no live observer.
                if let file = post.files.first, model.store.attachments.info(for: file)?.aspect != nil,
                   let cached = heights[id],
                   NativeMessageCell.height(post: post, grouped: item.grouped, store: model.store, width: width) != cached {
                    resize(id, height: nil)
                }
            }
            #if MFLOW_TRANSCRIPT_BENCHMARK
            native.frameMarker = post.id == model.posts.last?.id ? (model.channel.isDM ? .magenta : .cyan) : nil
            #endif
            if item.isQueued {
                native.messageActions.reset()
            } else {
                native.messageActions.bind(post: post, channel: model.channel, grouped: item.grouped,
                                           store: model.store, environment: environment,
                                           openThread: model.openThread.map { open in { open(post.id) } })
            }
            native.updateVisibility(active: model.active)
        } else if let hosted = cell as? HostedTranscriptCell {
            hosted.bind(HostedRow(item: item, width: width, environment: environment) { [weak self, weak hosted] height in
                self?.resize(id, height: height, source: hosted, measuredWidth: measuredWidth)
            })
        }
    }

    private func resize(_ id: ID, height: CGFloat?, source: HostedTranscriptCell? = nil, measuredWidth: CGFloat? = nil) {
        DispatchQueue.main.async { [weak self, weak source] in
            guard let self, let model, model.active, let row = keys.firstIndex(where: { $0.id == id }),
                  keys[row].native == (height == nil), height != heights[id] else { return }
            if let measuredWidth {
                guard width == measuredWidth, source?.host?.rootView.item.id == id else { return }
            }
            let anchor = currentAnchor()
            updating = true
            heights[id] = height
            withoutAnimation { table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: row)) }
            finishUpdate(anchor: anchor)
        }
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? NativeMessageCell)?.updateVisibility(active: model.active)
    }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        if rowView === enteringRow {
            rowView.layer?.removeAnimation(forKey: "messageEntrance")
            enteringRow = nil
        }
        if let cell = rowView.view(atColumn: 0) as? NativeMessageCell {
            if hovered === cell { hover(at: nil) }
            cell.updateVisibility(active: false)
        }
    }

    // Track the reading position by identity and intra-row distance. A nil anchor
    // sticks to the end when rows change size, history is prepended or the pane resizes.
    private var end: CGFloat { keys.isEmpty ? 0 : table.rect(ofRow: keys.count - 1).maxY }

    private func currentAnchor() -> Anchor? {
        let viewport = scroll.exposedTranscriptBounds
        let top = viewport.minY
        guard width > 0, end - viewport.maxY > 2 || keys.last?.id == .newer else { return nil }
        let row = table.row(at: NSPoint(x: 1, y: max(0, top)))
        guard keys.indices.contains(row) else { return nil }
        return Anchor(id: keys[row].id, offset: top - table.rect(ofRow: row).minY, origin: top)
    }

    private func finishUpdate(anchor: Anchor?, oldOrigin: CGFloat? = nil) {
        let position = model.request
        let viewport = scroll.exposedTranscriptBounds
        let submission = position.generation != appliedGeneration ? position.submission : nil
        var y = anchor?.origin ?? end - viewport.height
        if position.generation != appliedGeneration {
            if let id = position.id {
                let targets: [ID] = position.anchor == .top ? [.unread(id), .day(id), .message(id)] : [.message(id)]
                if let row = targets.lazy.compactMap({ target in self.keys.firstIndex { $0.id == target } }).first {
                    let rect = table.rect(ofRow: row)
                    y = rect.minY + (rect.height - viewport.height) * position.anchor.y
                    appliedGeneration = position.generation
                }
            } else {
                y = end - viewport.height
                appliedGeneration = position.generation
            }
        } else if let anchor, let row = keys.firstIndex(where: { $0.id == anchor.id }) {
            y = table.rect(ofRow: row).minY + anchor.offset
        }
        y = max(0, min(end - viewport.height, y))
        if viewport.minY != y {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        // A long jump can materialize rows whose heights AppKit only estimated.
        // Resolve the measured bottom in this same update, before animating.
        if submission != nil {
            let measured = max(0, end - viewport.height)
            if abs(measured - y) > 0.5 {
                y = measured
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        updating = false
        if submission != nil || pendingEntrance != nil {
            updateEntrance(submission, displacement: y - (oldOrigin ?? viewport.minY))
        }
        refreshViewport()
        if model.active { environment.transcriptHoverRegion?.refreshPointer() }
    }

    // Commit the final scroll position and row heights once. Only the presentation
    // layers move, leaving selection, read receipts and scroll anchoring intact.
    private func updateEntrance(_ submission: ChatStore.Submission?, displacement: CGFloat) {
        guard model.active, !environment.accessibilityReduceMotion else { cancelEntrance(); return }
        let now = CACurrentMediaTime()
        let start: CFTimeInterval
        let row: Int?
        if let submission {
            cancelEntrance()
            start = now
            switch submission {
            case let .delivered(id):
                row = keys.lastIndex { $0.id == .message(id) }
            case let .queued(id):
                pendingEntrance = (id, start)
                row = keys.lastIndex { $0.id == .queued(id) }
                    ?? model.items.lastIndex { $0.post?.pendingPostID == id }
            }
        } else if let pending = pendingEntrance {
            guard now - pending.start < Self.entranceDuration else { pendingEntrance = nil; return }
            // Continue the same swipe when a fast server echo replaces the queued row.
            start = pending.start
            row = model.items.lastIndex { !$0.isQueued && $0.post?.pendingPostID == pending.id }
            if row != nil { pendingEntrance = nil }
        } else { return }

        let timing = CAMediaTimingFunction(controlPoints: 0.2, 0.75, 0.25, 1)
        if abs(displacement) > 0.5, abs(displacement) < scroll.exposedTranscriptBounds.height / 2 {
            let clip = scroll.contentView
            clip.wantsLayer = true
            let glide = CABasicAnimation(keyPath: "bounds.origin.y")
            glide.isAdditive = true
            glide.fromValue = -displacement
            glide.toValue = 0
            // A composer resize or a different measured height on confirmation
            // contributes its own delta without replacing the in-flight glide.
            glide.duration = max(0.08, Self.entranceDuration - (now - start))
            glide.timingFunction = timing
            clip.layer?.add(glide, forKey: submission == nil ? "sendAdjustment" : "sendGlide")
        }
        guard let row, table.rect(ofRow: row).intersects(scroll.exposedTranscriptBounds),
              let view = table.rowView(atRow: row, makeIfNecessary: true) else { return }
        guard view !== enteringRow else { return }
        enteringRow = view
        view.wantsLayer = true
        let swipe = CABasicAnimation(keyPath: "transform.translation.x")
        swipe.fromValue = environment.layoutDirection == .rightToLeft ? -28 : 28
        swipe.toValue = 0
        swipe.duration = Self.entranceDuration
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.16
        let group = CAAnimationGroup()
        group.animations = [swipe, fade]
        group.duration = Self.entranceDuration
        group.beginTime = start
        group.timingFunction = timing
        view.layer?.add(group, forKey: "messageEntrance")
    }

    private func cancelEntrance() {
        pendingEntrance = nil
        enteringRow?.layer?.removeAnimation(forKey: "messageEntrance")
        enteringRow = nil
        scroll.contentView.layer?.removeAnimation(forKey: "sendGlide")
        scroll.contentView.layer?.removeAnimation(forKey: "sendAdjustment")
    }

    @objc private func startedScrolling() {
        cancelEntrance()
        model?.interacted()
    }

    @objc private func boundsChanged() {
        guard !updating, model != nil, width > 0 else { return }
        environment.transcriptHoverRegion?.didScroll()
        refreshViewport()
    }

    private func refreshViewport() {
        guard model.active else { return }
        table.enumerateAvailableRowViews { view, _ in
            (view.view(atColumn: 0) as? NativeMessageCell)?.updateVisibility(active: true)
        }
        let clip = scroll.exposedTranscriptBounds
        let distance = end - clip.maxY
        var state = TranscriptViewportState(atTop: clip.minY <= 2, atBottom: distance <= 4, nearBottom: distance < 85)
        if !model.trackedPostIDs.isEmpty, clip.height > 0 {
            // AppKit keeps extra cells around the viewport. Count a reply only once
            // its end and at least half a row (or half a screen for tall posts) are visible.
            for row in Range(table.rows(in: clip)) ?? 0..<0 {
                guard case let .message(id) = keys[row].id, model.trackedPostIDs.contains(id) else { continue }
                let rect = table.rect(ofRow: row)
                if rect.maxY <= clip.maxY + 1, rect.intersection(clip).height >= min(rect.height, clip.height) / 2 {
                    state.visibleTrackedIDs.insert(id)
                }
            }
        }
        guard lastViewport != state else { return }
        lastViewport = state
        DispatchQueue.main.async { [weak self] in
            guard let self, lastViewport == state else { return }
            model?.viewport(state)
        }
    }

    private func hover(at point: NSPoint?) {
        var next: NativeMessageCell?
        if let point, model?.active == true {
            let row = table.row(at: table.convert(point, from: nil))
            if row >= 0 { next = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NativeMessageCell }
        }
        guard next !== hovered else { return }
        hovered?.setHovered(false)
        hovered = next
        next?.setHovered(true, viewport: environment.transcriptHoverRegion)
    }
}
