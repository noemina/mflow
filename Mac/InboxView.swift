import MFlowCore
import SwiftUI

struct WorkspaceFilterPill: View {
    let title: String
    var count: Int? = nil
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                if let count { Text(count.formatted()).fontWeight(.regular).monospacedDigit().opacity(0.75) }
            }
            .font(.caption.weight(.semibold)).fixedSize()
            .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary.opacity(0.7)), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The POST response can arrive before unread restoration releases the outbox entry.
/// Present one row for both states, keyed by the original submission.
struct InboxReplies {
    let queued: [QueuedMessage]
    let count: Int
    private let clientIDs: [String: String]

    init(item: InboxItem, outbox: [QueuedMessage]) {
        let sent = item.sentReplies ?? []
        clientIDs = Dictionary(uniqueKeysWithValues: sent.compactMap { post in
            post.pendingPostID.map { (post.id, $0) }
        })
        let confirmed = Set(clientIDs.values)
        queued = outbox.filter { $0.unreadInboxItemID == item.id && !confirmed.contains($0.id) }
        count = sent.count + queued.count
    }

    func rows(in posts: [MMPost], expanded: Set<String>) -> [ChannelTimelineRow] {
        ChannelTimelineRow.rows(in: posts, firstUnreadID: nil, expandedIDs: expanded).map { row in
            guard let id = clientIDs[row.id], !id.isEmpty else { return row }
            return ChannelTimelineRow(id: id, index: row.index, content: row.content)
        }
    }
}

struct InboxView: View {
    let store: ChatStore
    var open: (JumpRoute) -> Void
    var receivesExternalFocus = true
    @State private var selection = InboxSelection()
    @State private var editingID: String?
    @State private var previewKey: String?
    @State private var focusRequest = 0
    @State private var threadTarget: MMPost?
    @State private var editRequest: UUID?
    @State private var messageEdit = ComposerMessageEdit()
    @State private var spaceOwner = UUID()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var listFocus: Bool
    @Environment(\.attachmentWindow) private var attachmentWindow
    @State private var expanded: Set<String> = []
    @State private var expandedMembershipIDs: Set<String> = []
    @State private var composerID: String?
    @State private var hoveredCard: String?
    @State private var moreQuiet = false
    @State private var hoveredTitle: String?

    private var inbox: InboxStore { store.inbox }
    private var filtered: [InboxItem] { selection.filtered(inbox.items) }
    private var active: InboxItem? { selection.active(inbox.items) }
    private var conversations: [InboxConversation] { InboxConversation.rows(for: filtered) }
    private var selectedConversation: InboxConversation? {
        guard let id = active?.id else { return nil }
        return conversations.first { $0.contains(id) }
    }
    enum DisplayState { case feed, caughtUp, loading, unavailable }

    var displayState: DisplayState {
        if !inbox.items.isEmpty { return .feed }
        // A completed empty inbox is just as useful during a refresh as a populated one.
        if inbox.snapshot.hasLoadedMemberships { return .caughtUp }
        if inbox.busy || (!store.isOffline && inbox.errorMessage == nil && store.errorMessage == nil) { return .loading }
        return .unavailable
    }

    private var subtitle: Text {
        switch displayState {
        case .loading: Text("Checking for unread messages…")
        case .unavailable: Text("Unavailable")
        case .caughtUp: Text("Nothing unread")
        case .feed: Text("^[\(inbox.totalUnread) unread message](inflect: true) in ^[\(inbox.conversationCount) conversation](inflect: true)")
        }
    }

    private var loadingState: some View {
        let progress = inbox.loadProgress
        return VStack(spacing: 10) {
            Image(systemName: "tray")
                .font(.system(size: 26, weight: .medium)).foregroundStyle(Color.accentColor)
                .frame(width: 64, height: 64).background(Color.accentColor.opacity(0.12), in: Circle())
                .accessibilityHidden(true)
            Text("Checking your inbox").font(.title2.bold()).padding(.top, 4)
            Group {
                if let progress, progress.total > 0 {
                    Text("Checked \(progress.completed) of \(progress.total) conversations").monospacedDigit()
                } else if progress != nil {
                    Text("Finishing up…")
                } else {
                    Text("Looking for unread channels and threads…")
                }
            }.foregroundStyle(.secondary).multilineTextAlignment(.center)
            Group {
                if let progress, progress.total > 0 {
                    ProgressView(value: Double(progress.completed), total: Double(progress.total))
                        .accessibilityLabel("Conversations checked")
                } else {
                    ProgressView().accessibilityLabel("Checking inbox")
                }
            }.progressViewStyle(.linear).controlSize(.small).frame(maxWidth: 200).padding(.top, 8)
        }
        .padding(.horizontal, 24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var layout: some View {
            VStack(spacing: 0) {
                if let error = inbox.errorMessage { errorBanner(error) }
                if let item = inbox.readBannerItem {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                        Text(item.root == nil ? "Conversation marked as read" : "Thread marked as read")
                            .fontWeight(.medium).fixedSize(horizontal: true, vertical: false)
                        Text(verbatim: item.channel.workspaceTitle)
                            .lineLimit(1).truncationMode(.tail).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button("Undo") { undoRead() }
                            .controlSize(.small).buttonStyle(.bordered)
                            .help("Restore unread messages (⌘Z)")
                    }
                    .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                    .frame(maxWidth: 520)
                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                }
                switch displayState {
                case .loading: loadingState
                case .unavailable:
                    ContentUnavailableView("Inbox unavailable", systemImage: "tray",
                                           description: Text("Refresh when connected to Mattermost."))
                case .caughtUp: caughtUp
                case .feed: feed.transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: inbox.readBannerItem?.id)
    }

    var body: some View {
        layout
        .background {
            Color.clear.focusable().focusEffectDisabled().focused($listFocus)
                .onKeyPress(phases: [.down]) { press in handle(press) }
                .accessibilityHidden(true)
        }
        .environment(\.attachmentSpaceOwner, spaceOwner)
        .defaultFocus($listFocus, true)
        .onAppear {
            listFocus = true
            attachmentWindow?.claimSpace(for: spaceOwner)
            consumeExternalFocus()
        }
        .onDisappear {
            attachmentWindow?.releaseSpace(for: spaceOwner)
        }
        .onChange(of: listFocus) { _, focused in if focused { attachmentWindow?.claimSpace(for: spaceOwner) } }
        .onChange(of: active?.id) { _, id in
            previewKey = nil
            if let composerID, composerID != id { endEditing() }
            editRequest = nil
            messageEdit = ComposerMessageEdit()
            if listFocus || editingID != nil {
                attachmentWindow?.claimSpace(for: spaceOwner)
                let currentFiles = active.map { files(in: $0) } ?? []
                let selectionIsInItem = currentFiles.contains { file in
                    file.id == attachmentWindow?.selectedID || file.id == attachmentWindow?.hoveredID
                }
                if !selectionIsInItem { attachmentWindow?.resetFocus() }
            }
        }
        .onChange(of: conversations.flatMap(\.itemIDs)) { old, current in
            selection.reconcile(previous: old, current: current)
            consumeExternalFocus()
        }
        .onChange(of: Set(inbox.items.map(\.kind))) { _, kinds in
            if kinds.count <= 1 { selection.filter = nil }
        }
        .onChange(of: inbox.focusedItemID) { _, _ in consumeExternalFocus() }
        .navigationTitle("Inbox")
        .navigationSubtitle(subtitle)
    }

    // MARK: List

    /// Every conversation that needs attention is a card, read from top to bottom.
    private var feed: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        let items = conversations
                        let selectedID = active?.id
                        if items.isEmpty {
                            Text("No unread " + (selection.filter?.rawValue.lowercased() ?? "messages"))
                                .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 30)
                        }
                        ForEach(items) { conversation in
                            let focused = selectedID.map(conversation.contains) == true
                            let item = focused && conversation.relatedThread?.id == selectedID ? conversation.relatedThread ?? conversation.primary : conversation.primary
                            card(conversation, item: item, focused: focused)
                                .transition(.asymmetric(insertion: .identity, removal: .opacity.combined(with: .offset(x: 24))))
                                .id(conversation.id)
                        }
                        if !inbox.skimChannels.isEmpty && selection.filter == nil {
                            VStack(alignment: .leading, spacing: 1) { quietSection }
                        }
                        if inbox.snoozedCount > 0 { snoozedNote.padding(.horizontal, 12) }
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: selectedConversation?.id)
                    .padding(.horizontal, 18).padding(.top, 4).padding(.bottom, 14)
                }
                .transcriptHoverViewport()
                .safeAreaBar(edge: .top, spacing: 0) {
                    if selection.filter != nil || Set(inbox.items.map(\.kind)).count > 1 { filters }
                }
                .onChange(of: selectedConversation?.id) { _, id in
                    if let id { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { reader.scrollTo(id) } }
                }
            }
            Text("J K move · E done · R reply · → open")
                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                .padding(.horizontal, 18).padding(.vertical, 7)
        }
    }

    private var filters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                filterPill("All", nil)
                ForEach(InboxSelection.order.filter { inbox.conversationCount(for: $0) > 0 || selection.filter == $0 }, id: \.self) { filterPill($0.short, $0) }
            }.padding(.horizontal, 18).padding(.vertical, 8)
        }.scrollIndicators(.hidden)
    }

    private func filterPill(_ title: String, _ kind: InboxKind?) -> some View {
        let count = kind.map(inbox.conversationCount(for:)) ?? inbox.conversationCount
        return WorkspaceFilterPill(title: title, count: count > 0 ? count : nil, selected: selection.filter == kind) {
            selection.filter = kind
            selection.focusedID = filtered.first?.id
        }
    }

    private func author(_ post: MMPost) -> String {
        inbox.authors[post.userID]?.displayName ?? store.users[post.userID]?.displayName ?? "Member"
    }

    @ViewBuilder private func lead(_ item: InboxItem) -> some View {
        if item.channel.type == "D" {
            WorkspaceAvatar(name: item.channel.workspaceTitle, id: item.channel.id, size: 32, user: store.user.flatMap { item.channel.directPartnerID(for: $0.id) })
        } else {
            let symbol = item.channel.channelSymbol
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 32).background(Color.accentColor.opacity(0.11), in: Circle())
        }
    }

    private var snoozedNote: some View {
        HStack(spacing: 6) {
            Image(systemName: "clock").foregroundStyle(.secondary)
            Text("^[\(inbox.snoozedCount) conversation](inflect: true) waiting for a reminder").foregroundStyle(.secondary)
            Button("Show now") { inbox.showSnoozed() }.buttonStyle(.link)
        }.font(.callout)
    }

    /// Channels that are not followed closely: compact rows after the conversations that need attention.
    @ViewBuilder private var quietSection: some View {
        let channels = inbox.skimChannels
        DisclosureGroup(isExpanded: $moreQuiet) {
            ForEach(channels) { channel in
                Button { open(.channel(channel.id)) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: channel.type == "P" ? "lock" : "number").font(.caption).frame(width: 32)
                        Text(verbatim: channel.workspaceTitle).lineLimit(1)
                        if let team = channel.teamDisplayName { Text(verbatim: team).font(.caption2).lineLimit(1).layoutPriority(-1) }
                        Spacer(minLength: 4)
                        Text(inbox.unread(in: channel).formatted()).font(.caption).monospacedDigit()
                    }
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Open channel")
                .contextMenu {
                    MarkConversationReadButton(store: store, channel: channel)
                    OpenConversationWindowButton(route: .channel(channel.id))
                }
            }
        } label: {
            Text("^[\(channels.count) other channel](inflect: true) with unread messages")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    // MARK: Reading pane

    private func subtitle(_ item: InboxItem) -> Text {
        switch item.kind {
        case .thread: return Text("Thread · ^[\(item.unreadCount) new reply](inflect: true)")
        case .direct: return Text("\(item.channel.type == "G" ? "Group message" : "Direct message") · \(item.unreadCount) new")
        case .mentions:
            return item.omittedCount > 0
                ? Text("^[\(item.unreadCount) mention](inflect: true) · ^[\(item.omittedCount) other message](inflect: true) left out")
                : Text("^[\(item.unreadCount) mention](inflect: true)")
        case .following: return Text("\(item.unreadCount) new")
        }
    }

    private func activityTab(_ label: Text, id: String, selected: String) -> some View {
        let active = id == selected
        return Button {
            guard !active else { return }
            selection.focusedID = id
            endEditing()
        } label: {
            label.font(.caption.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(active ? Color.accentColor.opacity(0.12) : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .circular) }

    private func card(_ conversation: InboxConversation, item: InboxItem, focused: Bool) -> some View {
        let partner = store.user.flatMap { item.channel.directPartnerID(for: $0.id) }
        let emphasized = focused || hoveredCard == item.id
        let replies = InboxReplies(item: item, outbox: store.queuedMessages)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                lead(item)
                VStack(alignment: .leading, spacing: 1) {
                    Button {
                        open(item.root.map { .thread(containing: $0) } ?? .channel(item.channel.id))
                    } label: {
                        HStack(spacing: 5) {
                            // The root message opens a thread card, so its title names the place instead of repeating it.
                            Text(verbatim: item.channel.workspaceTitle)
                                .authorLink(partner ?? "")
                                .font(.headline).underline(!item.channel.isDM && hoveredTitle == item.id).lineLimit(1)
                            if let partner {
                                CustomStatusBadge(person: store.users[partner] ?? inbox.authors[partner])
                            }
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(hoveredTitle == item.id ? Color.accentColor : .primary)
                    .onHover { hoveredTitle = $0 ? item.id : hoveredTitle == item.id ? nil : hoveredTitle }.pointerStyle(.link)
                    .conversationHelp(item.root == nil ? Text("Open conversation") : Text("Open thread"), partner: partner)
                    .accessibilityHint(item.root == nil ? "Opens this conversation" : "Opens this thread")
                    if focused, conversation.relatedThread != nil {
                        ChannelTeamTag(store: store, channel: item.channel)
                    } else {
                        HStack(spacing: 5) {
                            ChannelTeamTag(store: store, channel: item.channel, separator: true)
                            if item.root != nil { Image(systemName: "arrowshape.turn.up.left").font(.caption).foregroundStyle(.secondary) }
                            subtitle(item).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 8)
                if let last = item.posts.last { timestamp(last) }
            }
            .padding(.horizontal, 14).padding(.top, 11).padding(.bottom, 4)
            .contextMenu {
                if let thread = conversation.relatedThread {
                    Button("Show Thread Replies in Inbox") { selection.focusedID = thread.id; endEditing() }
                }
                Button(item.root == nil ? "Open first unread message" : "Open thread") { open(item.openRoute) }
                OpenConversationWindowButton(route: item.openRoute)
                Button("Reply") { beginEditing(item) }
                Button("Mark unread") { Task { await inbox.keepUnread(item) } }
            }
            if focused, let thread = conversation.relatedThread {
                HStack(spacing: 5) {
                    activityTab(Text("^[\(conversation.primary.unreadCount) mention](inflect: true)"),
                                id: conversation.primary.id, selected: item.id)
                    activityTab(Text("^[\(thread.unreadCount) thread reply](inflect: true)"),
                                id: thread.id, selected: item.id)
                }
                .padding(.leading, 56).padding(.trailing, 10)
                if item.kind == .mentions, item.omittedCount > 0 {
                    Text("^[\(item.omittedCount) other message](inflect: true) left out")
                        .font(.caption).foregroundStyle(.secondary).padding(.leading, 56)
                }
            }
            transcript(item, partner: partner, replies: replies)
            HStack(spacing: 12) {
                if composerID != item.id {
                    Button(item.root == nil ? "Reply" : "Reply in thread", systemImage: "arrowshape.turn.up.left") { beginEditing(item) }
                        .buttonStyle(.borderless).font(.callout).foregroundStyle(.secondary)
                        .help("Reply here (R when selected)")
                }
                Spacer()
                InboxExplanation(store: store, item: item)
                Button("Remind me in an hour", systemImage: "clock") { Task { await inbox.remind(item) } }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remind me in an hour (H)")
                Button { Task { await inbox.markRead(item) } } label: { Label("Done", systemImage: "checkmark") }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                    .tint(emphasized ? Color.accentColor : Color.secondary)
                    .help(item.root == nil ? "Mark this conversation as read (E)" : "Mark this thread as read (E)")
            }
            .padding(.leading, 56).padding(.trailing, 14).padding(.bottom, 10)
            if focused, composerID == item.id { replyField(item) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(cardShape)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: replies.count)
        .background(.quaternary.opacity(0.35), in: cardShape)
        .overlay {
            cardShape
                .strokeBorder(focused ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), lineWidth: 1)
        }
        .contentShape(cardShape)
        .onHover { hovering in hoveredCard = hovering ? item.id : (hoveredCard == item.id ? nil : hoveredCard) }
        .onTapGesture {
            if !focused, composerID != item.id { selection.focusedID = item.id; endEditing() }
        }
        .environment(\.messageTeamID, item.channel.teamID)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(focused ? .isSelected : [])
    }

    private func transcript(_ item: InboxItem, partner: String?, replies: InboxReplies) -> some View {
        let collapsed = inbox.settings.collapseThreshold > 0 && item.posts.count > inbox.settings.collapseThreshold && !expanded.contains(item.id)
        let posts = item.transcript()
        let context = (item.root.map { [$0] } ?? []) + posts
        let visible = (collapsed ? item.transcript(collapsed: true) : posts)
            + replies.queued.map { $0.pendingPost(userID: store.user?.id ?? "") }
        let rows = replies.rows(in: visible, expanded: expandedMembershipIDs)
        return VStack(alignment: .leading, spacing: 6) {
                    if let root = item.root {
                        quotation(root, partner: partner, context: context)
                        let earlier = root.replyCount - posts.count
                        if earlier > 0 {
                            Button { open(item.openRoute) } label: { Text("^[\(earlier) earlier reply](inflect: true)") }
                                .buttonStyle(.link).font(.callout).padding(.leading, 42)
                        }
                    }
                    if collapsed {
                        Button("Show \(item.posts.count - 3) earlier messages") { expanded.insert(item.id) }
                            .buttonStyle(.link).font(.callout).padding(.leading, 42)
                    }
                    ForEach(rows) { row in
                        let post = visible[row.index]
                        let pending = replies.queued.first { $0.id == post.id }
                        let previous = row.index > 0 ? visible[row.index - 1] : nil
                        let grouped = (previous == nil && post.userID == partner) || post.groups(with: previous)
                        TimelinePostContent(row: row, expandedIDs: $expandedMembershipIDs) {
                            if item.kind == .mentions, !post.rootID.isEmpty, previous?.rootID != post.rootID,
                               !visible.contains(where: { $0.id == post.rootID }) {
                                if let parent = inbox.snapshot.threads[post.rootID]?.post {
                                    quotation(parent, partner: partner, context: context)
                                } else {
                                    LinkedMessagePreview(id: post.rootID).padding(.leading, 42)
                                }
                            }
                            if let previous, post.id != item.posts.last?.id, post.createdAt.timeIntervalSince(previous.createdAt) >= 3600 {
                                if pending != nil {
                                    Text(post.createdAt, style: .time).font(.caption).foregroundStyle(.secondary).padding(.leading, 42)
                                } else {
                                    timestamp(post).padding(.leading, 42)
                                }
                            }
                            message(post, context: context, item: item, grouped: grouped, pending: pending,
                                    sending: pending.map { store.isDelivering($0.id) } ?? false)
                                .padding(.top, grouped ? 0 : 6)
                        }
                        .transition(reduceMotion || post.userID != store.user?.id ? .identity :
                            .asymmetric(insertion: .opacity.combined(with: .offset(x: 20)), removal: .identity))
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func quotation(_ post: MMPost, partner: String?, context: [MMPost]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { open(.thread(containing: post)) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    if post.userID != partner || post.userID == store.user?.id {
                        Text(verbatim: post.userID == store.user?.id ? "You" : author(post)).fontWeight(.medium)
                    }
                    MessageInline.text(post.message.isEmpty ? post.files.first?.name ?? "Attachment" : post.message, size: NSFont.smallSystemFontSize)
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Open thread")
            if !post.fileIDs.isEmpty || !post.files.isEmpty {
                PostAttachments(post: post, context: context, store: store.attachments)
            }
        }
        .padding(.leading, 10).overlay(alignment: .leading) { Capsule().fill(.tertiary).frame(width: 3) }
        .padding(.leading, 42).padding(.bottom, 4)
    }

    private func timestamp(_ post: MMPost) -> some View {
        Button { open(.message(channelID: post.channelID, postID: post.id)) } label: {
            Text(post.createdAt, style: .time).font(.caption).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open message from \(author(post)) in context")
        .help("Open this message in context")
    }

    func message(_ post: MMPost, context: [MMPost], item: InboxItem, grouped: Bool,
                 pending: QueuedMessage?, sending: Bool) -> some View {
        let username = author(post)
        return HStack(alignment: .top, spacing: 10) {
            // A delivery indicator must never squeeze the author or change line wrapping.
            ZStack {
                if grouped { Color.clear.frame(width: 32, height: 1) }
                else { WorkspaceAvatar(name: username, id: post.userID, size: 32, user: post.userID) }
            }
            .overlay(alignment: grouped ? .top : .bottomTrailing) {
                if sending {
                    Image(systemName: "clock").font(.caption2).foregroundStyle(.secondary)
                        .padding(2).background(.regularMaterial, in: Circle()).accessibilityLabel("Sending")
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                if !grouped {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: username).fontWeight(.semibold).authorLink(post.userID)
                        CustomStatusBadge(person: store.users[post.userID] ?? store.inbox.authors[post.userID])
                    }
                }
                if let pending, !sending {
                    Text(pending.failure ?? "Waiting to send").font(.caption).foregroundStyle(.secondary)
                }
                if !post.message.isEmpty {
                    ChannelMarkdown(text: post.message)
                        .overlay(alignment: .leading) {
                            if item.kind == .mentions, post.userID != store.user?.id {
                                Capsule().fill(.orange.opacity(0.65)).frame(width: 2)
                                    .offset(x: -6).allowsHitTesting(false)
                            }
                        }
                }
                if let pending {
                    QueuedAttachments(entry: pending)
                } else if !post.fileIDs.isEmpty || !post.files.isEmpty {
                    PostAttachments(post: post, context: context, store: store.attachments)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .help(post.createdAt.formatted(date: .abbreviated, time: .shortened))
        .contextMenu {
            if pending == nil {
                Button("Open Message in Context") { open(.message(channelID: post.channelID, postID: post.id)) }
                if item.root == nil { Button("Reply in Thread") { replyInThread(to: post, item: item) } }
                MarkMessageUnreadButton(store: store, channel: item.channel, post: post)
                MarkConversationReadButton(store: store, channel: item.channel, thread: store.inbox.snapshot.threads[item.root?.id ?? post.rootID])
            }
        }
    }

    /// Every card can be answered in place. Thread targets and message edits belong to the focused card.
    private func replyField(_ item: InboxItem) -> some View {
        let target = threadTarget
        let rootID = item.root?.id ?? target.map { $0.rootID.isEmpty ? $0.id : $0.rootID }
        let key = rootID.map { item.channel.id + ":" + $0 } ?? item.channel.id
        return VStack(alignment: .leading, spacing: 6) {
            if item.root == nil, let target {
                HStack {
                    Label("Thread", systemImage: "bubble.left.and.bubble.right")
                    Text(verbatim: author(target)).authorLink(target.userID)
                    Text(verbatim: target.message).lineLimit(1).foregroundStyle(.secondary)
                    Spacer()
                    Button("Reply in conversation", systemImage: "xmark") {
                        threadTarget = nil
                        beginEditing(item)
                    }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Reply in conversation")
                }.font(.caption)
            }
            if let post = messageEdit.post, post.channelID == item.channel.id,
               rootID.map({ post.rootID == $0 || post.id == $0 }) ?? post.rootID.isEmpty {
                ChannelComposer(store: store, key: key, channelID: item.channel.id, rootID: rootID, placeholder: "Edit message",
                                text: Binding(get: { store.draftText(in: key) }, set: { store.setDraftText($0, in: key) }),
                                isSending: false, send: {}, mentionPosts: item.mentionPosts)
                    .environment(\.messageEdit, messageEdit)
            } else {
                StagedAttachmentStrip(store: store.attachments, key: key)
                RemoteDraftAttachments(store: store, key: key)
                if store.draftRequiresMattermost(in: key) {
                    Text("Send this draft in Mattermost to preserve its message options.").font(.caption)
                }
                replyRow(item, key: key, rootID: rootID)
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 12).padding(.top, 6)
        .onChange(of: key) { previewKey = nil; editRequest = nil; messageEdit = ComposerMessageEdit() }
        .onChange(of: messageEdit.post?.id) { old, new in
            if old != nil, new == nil, active?.id == item.id { beginEditing(item) }
        }
        .onChange(of: store.draftText(in: key)) { _, text in
            if !text.isEmpty { editRequest = nil }
            if text.isEmpty, previewKey == key { previewKey = nil }
        }
        .modifier(EditLastMessage(store: store, channelID: item.channel.id, rootID: rootID, request: $editRequest, edit: messageEdit))
    }

    private func replyInThread(to post: MMPost, item: InboxItem) {
        beginEditing(item)
        threadTarget = post
    }

    private func replyRow(_ item: InboxItem, key: String, rootID: String?) -> some View {
        let previewing = previewKey == key
        let text = store.draftText(in: key)
        return HStack(spacing: 8) {
            if previewing {
                ComposerPreview(text: text)
            } else {
                InboxReplyField(text: Binding(get: { store.draftText(in: key) }, set: { store.setDraftText($0, in: key) }),
                                store: store, channelID: item.channel.id, rootID: rootID, posts: item.mentionPosts,
                                placeholder: rootID == nil ? "Reply to \(item.title)…" : "Reply in thread…",
                                focusRequest: editingID == item.id ? focusRequest : nil,
                                // AppKit can report editing changes while SwiftUI is updating the card.
                                onBegin: { Task { @MainActor in editingID = item.id } },
                                onEnd: { Task { @MainActor in if editingID == item.id { editingID = nil } } },
                                escape: endEditing,
                                editLast: { editRequest = UUID() },
                                submit: { read in send(item, key: key, rootID: rootID, read: read) })
            }
            ComposerPreviewButton(text: text, previewing: Binding(get: { previewKey == key }, set: { show in
                if show { previewKey = key }
                else { beginEditing(item) }
            }))
            let empty = previewing || store.draftRequiresMattermost(in: key)
                || (store.draftText(in: key).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && store.draftFileIDs(in: key).isEmpty && store.attachments.staged(for: key).isEmpty)
            Button { send(item, key: key, rootID: rootID, read: false) } label: {
                Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(empty ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.accentColor), in: Circle()).contentShape(Circle())
            }
            .buttonStyle(.plain).disabled(empty || store.isSubmittingDraft(key)).accessibilityLabel("Send")
            .help("Return to send · ⌘Return to send and mark read")
        }
        .padding(.leading, 16).padding(.trailing, 7).padding(.vertical, 7)
        .glassEffect(.regular, in: .rect(cornerRadius: 21))
    }

    // MARK: Quiet channels and the caught-up state

    private var caughtUp: some View {
        ScrollView {
            VStack(spacing: 32) {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark").font(.system(size: 26, weight: .semibold)).foregroundStyle(Color.accentColor)
                        .frame(width: 64, height: 64).background(Color.accentColor.opacity(0.12), in: Circle())
                        .accessibilityHidden(true)
                    Text("You’re all caught up").font(.title2.bold()).padding(.top, 4)
                    Text("No unread conversations in your Inbox.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
                    if inbox.snoozedCount > 0 { snoozedNote.padding(.top, 4) }
                }
                if !inbox.skimChannels.isEmpty { quietSection.frame(maxWidth: 620) }
            }
            .padding(.horizontal, 24).padding(.vertical, 48).frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
    }

    private func errorBanner(_ text: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange); Text(verbatim: text).lineLimit(2)
            Spacer(); Button("Dismiss", systemImage: "xmark", action: inbox.dismissError).labelStyle(.iconOnly)
        }.buttonStyle(.borderless).padding(8).background(.orange.opacity(0.09))
    }
    private func undoRead() {
        // A quick Undo can restore the row before the dismissal animation finishes.
        // Route keys to it as soon as it reappears, even during the ensuing refresh.
        guard let restoring = inbox.lastReadItem else { return }
        let previous = selection.focusedID
        selection.focusedID = restoring.id
        Task {
            guard let restored = await inbox.undoLastRead() else {
                if selection.focusedID == restoring.id { selection.focusedID = previous }
                return
            }
            if let filter = selection.filter, filter != restored.kind { selection.filter = nil }
            selection.focusedID = restored.id
            endEditing()
        }
    }
    private func send(_ item: InboxItem, key: String, rootID: String?, read: Bool) {
        guard previewKey != key else { return }
        let draft = store.draftText(in: key)
        let text = ComposerToken.finishingSmiley(in: draft)
        if text != draft { store.setDraftText(text, in: key) }
        Task { await inbox.reply(text, to: item, markRead: read, draftKey: key, threadRootID: rootID) }
    }

    private func consumeExternalFocus() {
        guard receivesExternalFocus, let id = inbox.focusedItemID, inbox.items.contains(where: { $0.id == id }) else { return }
        if let filter = selection.filter, !inbox.items.contains(where: { $0.id == id && $0.kind == filter }) { selection.filter = nil }
        selection.focusedID = id
        inbox.focusedItemID = nil
    }

    private func beginEditing(_ item: InboxItem) {
        if composerID != item.id { threadTarget = nil }
        previewKey = nil
        selection.focusedID = item.id
        focusRequest += 1
        composerID = item.id
        editingID = item.id
    }
    private func endEditing() {
        composerID = nil
        threadTarget = nil
        editingID = nil
        listFocus = true
    }

    private func files(in item: InboxItem) -> [MMFile] {
        ((item.root.map { [$0] } ?? []) + item.transcript()).flatMap { store.attachments.files(for: $0) }
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        // AppKit installs the field editor as soon as it is clicked. Its text editing
        // delegate can run after the first key, so consult the actual first responder.
        if NSApp.keyWindow?.firstResponder is NSTextView { return .ignored }
        if editingID != nil {
            if press.key == .escape { endEditing(); return .handled }
            return .ignored
        }
        if press.modifiers == .command, press.characters.lowercased() == "z", inbox.lastReadItem != nil {
            undoRead()
            return .handled
        }
        guard press.modifiers.isDisjoint(with: [.command, .control, .option]), let item = active else { return .ignored }
        let list = conversations
        switch press.characters.lowercased() {
        case "j", "k":
            guard let i = list.firstIndex(where: { $0.contains(item.id) }) else { return .ignored }
            let j = max(0, min(list.count-1, i + (press.characters.lowercased() == "j" ? 1 : -1)))
            if i != j { attachmentWindow?.resetFocus() }
            selection.focusedID = list[j].id
        case "e": Task { await inbox.markRead(item) }
        case "u":
            let next = selectedConversation.flatMap { selection.successor(to: $0.id, in: list.map(\.id)) }
            Task {
                await inbox.keepUnread(item)
                if inbox.snapshot.keptUnread?.contains(item.id) == true, active?.id == item.id { selection.focusedID = next }
            }
        case "h": Task { await inbox.remind(item) }
        case "r": beginEditing(item)
        default:
            if press.key == .rightArrow { open(item.openRoute) }
            else if press.key == .space {
                let files = files(in: item)
                guard let f = InboxSelection.previewFile(in: files, hovered: attachmentWindow?.hoveredID,
                                                         selected: attachmentWindow?.selectedID) else { return .ignored }
                store.attachments.quickLook(f, among: files, in: attachmentWindow)
            } else { return .ignored }
        }
        return .handled
    }
}

private extension InboxKind {
    var short: String {
        switch self { case .direct: "Direct"; case .following: "Channels"; case .thread: "Threads"; case .mentions: "Mentions" }
    }
}


private extension InboxItem {
    var mentionPosts: [MMPost] {
        guard let root else { return posts }
        return [root] + posts
    }
}
