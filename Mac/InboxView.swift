import MFlowCore
import SwiftUI

struct InboxView: View {
    let store: ChatStore
    var open: (JumpRoute) -> Void
    var receivesExternalFocus = true
    @State private var selection = InboxSelection()
    @State private var editingID: String?
    @State private var focusRequest = 0
    @State private var threadTarget: MMPost?
    @State private var editRequest: UUID?
    @State private var messageEdit = ComposerMessageEdit()
    @State private var spaceOwner = UUID()
    @FocusState private var listFocus: Bool
    @Environment(\.attachmentWindow) private var attachmentWindow
    @State private var expanded: Set<String> = []
    @State private var expandedMembershipIDs: Set<String> = []
    @State private var showQuiet = false
    @State private var allQuiet = false
    @State private var hoveringTitle = false

    private var inbox: InboxStore { store.inbox }
    private var filtered: [InboxItem] { selection.filtered(inbox.items) }
    private var active: InboxItem? { selection.active(inbox.items) }
    private var conversations: [InboxConversation] { InboxConversation.rows(for: filtered) }
    private var selectedConversation: InboxConversation? {
        guard let id = active?.id else { return nil }
        return conversations.first { $0.contains(id) }
    }
    private var loading: Bool {
        inbox.busy || (!inbox.snapshot.hasLoadedMemberships && !store.isOffline && inbox.errorMessage == nil && store.errorMessage == nil)
    }

    @ViewBuilder private var loadingState: some View {
        if let progress = inbox.loadProgress, progress.total > 0 {
            ProgressView(value: Double(progress.completed), total: Double(progress.total)) {
                Text("Checking unread conversations")
            } currentValueLabel: {
                Text("\(progress.completed) of \(progress.total)")
            }
            .frame(maxWidth: 240)
        } else {
            ProgressView("Checking for unread conversations…")
        }
    }

    private var layout: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                if let error = inbox.errorMessage { errorBanner(error) }
                if let item = inbox.lastReadItem {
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
                if inbox.items.isEmpty {
                    if loading { loadingState.frame(maxWidth: .infinity, maxHeight: .infinity) }
                    else if !inbox.snapshot.hasLoadedMemberships {
                        ContentUnavailableView("Inbox unavailable", systemImage: "tray",
                                               description: Text("Refresh when connected to Mattermost."))
                    }
                    else { caughtUp }
                } else {
                    HStack(spacing: 0) {
                        list.frame(width: min(360, max(240, geo.size.width * 0.38)))
                        Divider()
                        Group {
                            if showQuiet { quietPane }
                            else if let item = active {
                                pane(item).id(item.id).environment(\.messageTeamID, item.channel.teamID)
                            }
                            else { ContentUnavailableView("Nothing selected", systemImage: "tray") }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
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
            threadTarget = nil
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
            if let editingID, editingID != id { endEditing() }
        }
        .onChange(of: conversations.flatMap(\.itemIDs)) { old, current in
            selection.reconcile(previous: old, current: current)
            consumeExternalFocus()
        }
        .onChange(of: inbox.focusedItemID) { _, _ in consumeExternalFocus() }
        .onChange(of: inbox.skimChannels.isEmpty) { _, empty in if empty { showQuiet = false } }
        .navigationTitle("Inbox")
        .navigationSubtitle(inbox.items.isEmpty ? Text("Nothing unread")
                            : Text("\(inbox.totalUnread) unread in ^[\(InboxConversation.rows(for: inbox.items).count) conversation](inflect: true)"))
    }

    // MARK: List

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    filterPill("All", nil)
                    ForEach(InboxSelection.order.filter { inbox.count(for: $0) > 0 || selection.filter == $0 }, id: \.self) { filterPill($0.short, $0) }
                }.padding(.horizontal, 12).padding(.vertical, 8)
            }.scrollIndicators(.hidden)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        let items = conversations
                        let selectedID = active?.id
                        if items.isEmpty {
                            Text("No unread " + (selection.filter?.rawValue.lowercased() ?? "messages"))
                                .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 30)
                        }
                        ForEach(InboxSelection.order, id: \.self) { kind in
                            let group = items.filter { $0.primary.kind == kind }
                            if !group.isEmpty {
                                Text(kind.rawValue).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 2)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(group) { item in
                                    row(item, selected: !showQuiet && selectedID.map(item.contains) == true).id(item.id)
                                }
                            }
                        }
                        if !inbox.skimChannels.isEmpty && selection.filter == nil { quietRow }
                        if inbox.snoozedCount > 0 { snoozedNote.padding(.horizontal, 12).padding(.top, 10) }
                    }.padding(.horizontal, 8).padding(.bottom, 10)
                }
                .onChange(of: selectedConversation?.id) { _, id in
                    if let id { reader.scrollTo(id) }
                }
            }
            Text("J K move · E done · R reply · → open")
                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                .padding(.horizontal, 18).padding(.vertical, 7)
        }
    }

    private func filterPill(_ title: String, _ kind: InboxKind?) -> some View {
        let on = selection.filter == kind
        return Button {
            selection.filter = kind
            selection.focusedID = filtered.first?.id
            showQuiet = false
        } label: {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary.opacity(0.7)), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }

    private func author(_ post: MMPost) -> String {
        inbox.authors[post.userID]?.displayName ?? store.users[post.userID]?.displayName ?? "Member"
    }

    @ViewBuilder private func lead(_ item: InboxItem) -> some View {
        if item.root == nil, item.channel.type == "D" {
            WorkspaceAvatar(name: item.title, id: item.channel.id, size: 32, user: store.user.flatMap { item.channel.directPartnerID(for: $0.id) })
        } else {
            let symbol = item.root != nil ? "bubble.left" : item.channel.type == "G" ? "person.2" : item.channel.type == "P" ? "lock" : "number"
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 32).background(Color.accentColor.opacity(0.11), in: Circle())
        }
    }

    private func row(_ conversation: InboxConversation, selected: Bool) -> some View {
        let item = conversation.primary
        let mention = item.kind == .mentions
        return Button {
            showQuiet = false
            if !selected { selection.focusedID = item.id }
            endEditing()
        } label: {
            HStack(spacing: 10) {
                lead(item)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: item.title).fontWeight(.semibold).lineLimit(1)
                        if item.root == nil, !InboxStore.isDirect(item.channel), let team = item.channel.teamDisplayName {
                            Text(verbatim: team).font(.caption2).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
                        }
                        Spacer(minLength: 4)
                        if let last = item.posts.last { Text(last.createdAt, style: .time).font(.caption2).foregroundStyle(.secondary) }
                    }
                    HStack(spacing: 8) {
                        Group {
                            if let last = item.posts.last {
                                let line = last.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? (last.files.first?.name ?? "Attachment")
                                let name = author(last).split(separator: " ").first.map(String.init) ?? ""
                                Text(verbatim: item.channel.type == "D" && item.root == nil ? line : name + ": " + line)
                            } else { Text("No preview") }
                        }.font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                        if let thread = conversation.relatedThread {
                            Label(thread.unreadCount.formatted(), systemImage: "bubble.left")
                                .font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor)
                                .accessibilityLabel("^[\(thread.unreadCount) unread thread reply](inflect: true)")
                        }
                        Text(verbatim: (mention ? "@ " : "") + item.unreadCount.formatted()).font(.caption2.bold()).monospacedDigit().foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(mention ? AnyShapeStyle(.orange) : AnyShapeStyle(Color.accentColor), in: Capsule())
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            if let thread = conversation.relatedThread {
                Button("Show Thread Replies in Inbox") { showQuiet = false; selection.focusedID = thread.id; endEditing() }
            }
            Button(item.root == nil ? "Open first unread message" : "Open thread") { open(item.openRoute) }
            OpenConversationWindowButton(route: item.openRoute)
            Button("Reply") { beginEditing(item) }
            Button(conversation.relatedThread == nil ? "Mark read" : "Mark channel mentions as read") { Task { await inbox.markRead(item) } }
            Button("Keep unread") { Task { await inbox.keepUnread(item) } }
            Button("Remind me in an hour") { Task { await inbox.remind(item) } }
        }
    }

    private var snoozedNote: some View {
        HStack(spacing: 6) {
            Image(systemName: "clock").foregroundStyle(.secondary)
            Text("^[\(inbox.snoozedCount) conversation](inflect: true) waiting for a reminder").foregroundStyle(.secondary)
            Button("Show now") { inbox.showSnoozed() }.buttonStyle(.link)
        }.font(.callout)
    }

    private var quietRow: some View {
        Button { showQuiet = true; endEditing() } label: {
            HStack {
                Text("^[\(inbox.skimChannels.count) quiet channel](inflect: true) with news")
                Spacer()
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
            }
            .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 9)
            .background(showQuiet ? AnyShapeStyle(Color.accentColor.opacity(0.14)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).padding(.top, 10)
    }

    // MARK: Reading pane

    private func subtitle(_ item: InboxItem) -> Text {
        let place = (InboxStore.isDirect(item.channel) ? "" : "# ") + (item.channel.displayName.isEmpty ? item.channel.name : item.channel.displayName)
        switch item.kind {
        case .thread: return Text("Thread in \(place) · ^[\(item.unreadCount) new reply](inflect: true)")
        case .direct: return Text("\(item.channel.type == "G" ? "Group message" : "Direct message") · \(item.unreadCount) new")
        case .mentions:
            return item.omittedCount > 0
                ? Text("^[\(item.unreadCount) mention](inflect: true) · ^[\(item.omittedCount) other message](inflect: true) left out")
                : Text("^[\(item.unreadCount) mention](inflect: true)")
        case .following: return Text("\([item.channel.teamDisplayName, "\(item.unreadCount) new"].compactMap { $0 }.joined(separator: " · "))")
        }
    }

    private func pane(_ item: InboxItem) -> some View {
        return VStack(spacing: 0) {
            if let conversation = selectedConversation, let thread = conversation.relatedThread {
                Picker("Read", selection: Binding(get: { item.id }, set: { id in
                    selection.focusedID = id
                    endEditing()
                })) {
                    Text("^[\(conversation.primary.unreadCount) mention](inflect: true)").tag(conversation.id)
                    Text("^[\(thread.unreadCount) thread reply](inflect: true)").tag(thread.id)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.top, 10)
            }
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Button {
                        open(item.root.map { .thread(containing: $0) } ?? .channel(item.channel.id))
                    } label: {
                        HStack(spacing: 5) {
                            if item.root == nil, item.channel.type == "P" { Image(systemName: "lock.fill").font(.caption) }
                            else if item.root == nil, item.channel.type == "O" { Image(systemName: "number").font(.caption) }
                            Text(verbatim: item.title).font(.headline).underline(hoveringTitle).lineLimit(1)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(hoveringTitle ? Color.accentColor : .primary)
                    .onHover { hoveringTitle = $0 }.pointerStyle(.link)
                    .help(item.root == nil ? "Open conversation" : "Open thread")
                    .accessibilityHint(item.root == nil ? "Opens this conversation" : "Opens this thread")
                    subtitle(item).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("Remind me in an hour", systemImage: "clock") { Task { await inbox.remind(item) } }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remind me in an hour (H)")
                Button { Task { await inbox.markRead(item) } } label: { Label("Done", systemImage: "checkmark") }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.small)
                    .help(item.root == nil ? "Mark this conversation as read (E)" : "Mark this thread as read (E)")
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            Divider()
            transcript(item)
                .safeAreaInset(edge: .bottom, spacing: 0) { replyField(item) }
        }
    }

    private func transcript(_ item: InboxItem) -> some View {
        let collapsed = inbox.settings.collapseThreshold > 0 && item.posts.count > inbox.settings.collapseThreshold && !expanded.contains(item.id)
        let posts = item.transcript()
        let context = (item.root.map { [$0] } ?? []) + posts
        let visible = collapsed ? item.transcript(collapsed: true) : posts
        let rows = ChannelTimelineRow.rows(in: visible, firstUnreadID: nil, expandedIDs: expandedMembershipIDs)
        let confirmed = Set((item.sentReplies ?? []).compactMap(\.pendingPostID))
        let queued = store.queuedMessages.filter { $0.unreadInboxItemID == item.id && !confirmed.contains($0.id) }
        let lastReplyID = queued.last?.id ?? item.sentReplies?.last?.id
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if let root = item.root {
                        message(root, context: context, item: item)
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
                    UnreadMessagesDivider()
                    ForEach(rows) { row in
                        let post = visible[row.index]
                        let grouped = row.index > 0 && post.groups(with: visible[row.index - 1])
                        TimelinePostContent(row: row, expandedIDs: $expandedMembershipIDs) {
                            message(post, context: context, item: item, grouped: grouped)
                                .padding(.top, grouped ? 0 : 6)
                        }.id(row.id)
                    }
                    ForEach(queued) { reply in QueuedTranscriptRow(entry: reply, store: store).id(reply.id) }
                }
                .padding(18).frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .onChange(of: lastReplyID) { _, id in
                if let id { reader.scrollTo(id, anchor: .bottom) }
            }
        }
    }

    private func message(_ post: MMPost, context: [MMPost], item: InboxItem, grouped: Bool = false) -> some View {
        let username = author(post)
        return HStack(alignment: .top, spacing: 10) {
            if grouped { Color.clear.frame(width: 32, height: 1) }
            else { WorkspaceAvatar(name: username, id: post.userID, size: 32, user: post.userID) }
            VStack(alignment: .leading, spacing: 4) {
                if !grouped {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: username).fontWeight(.semibold)
                        Button { open(.message(channelID: post.channelID, postID: post.id)) } label: {
                            Text(post.createdAt, style: .time).font(.caption).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open message from \(username) in context")
                        .help("Open this message in context")
                        if item.root == nil {
                            Button("Reply in thread", systemImage: "bubble.left.and.bubble.right") {
                                replyInThread(to: post, item: item)
                            }.labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                                .help("Reply to this message in a thread")
                        }
                    }
                }
                if !post.message.isEmpty { ChannelMarkdown(text: post.message) }
                if !post.fileIDs.isEmpty || !post.files.isEmpty {
                    PostAttachments(post: post, context: context, store: store.attachments)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.contextMenu {
            Button("Open Message in Context") { open(.message(channelID: post.channelID, postID: post.id)) }
            if item.root == nil { Button("Reply in Thread") { replyInThread(to: post, item: item) } }
            MarkMessageUnreadButton(store: store, channel: item.channel, post: post)
        }
    }

    private func replyField(_ item: InboxItem) -> some View {
        let rootID = item.root?.id ?? threadTarget.map { $0.rootID.isEmpty ? $0.id : $0.rootID }
        let key = rootID.map { item.channel.id + ":" + $0 } ?? item.channel.id
        return VStack(alignment: .leading, spacing: 6) {
            if item.root == nil, let target = threadTarget {
                HStack {
                    Label("Thread · \(author(target))", systemImage: "bubble.left.and.bubble.right")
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
                                isSending: false, send: {})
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
        .onChange(of: key) { editRequest = nil; messageEdit = ComposerMessageEdit() }
        .onChange(of: messageEdit.post?.id) { old, new in
            if old != nil, new == nil, active?.id == item.id { beginEditing(item) }
        }
        .onChange(of: store.draftText(in: key)) { _, text in if !text.isEmpty { editRequest = nil } }
        .modifier(EditLastMessage(store: store, channelID: item.channel.id, rootID: rootID, request: $editRequest, edit: messageEdit))
    }

    private func replyInThread(to post: MMPost, item: InboxItem) {
        threadTarget = post
        beginEditing(item)
    }

    private func replyRow(_ item: InboxItem, key: String, rootID: String?) -> some View {
        HStack(spacing: 8) {
            InboxReplyField(text: Binding(get: { store.draftText(in: key) }, set: { store.setDraftText($0, in: key) }),
                            store: store, channelID: item.channel.id,
                            placeholder: rootID == nil ? "Reply to \(item.title)…" : "Reply in thread…",
                            focusRequest: editingID == item.id ? focusRequest : nil,
                            onBegin: { editingID = item.id },
                            onEnd: { if editingID == item.id { editingID = nil } },
                            escape: endEditing,
                            editLast: { editRequest = UUID() },
                            submit: { read in send(item, key: key, rootID: rootID, read: read) })
            ComposerPreviewButton(text: store.draftText(in: key))
            let empty = store.draftRequiresMattermost(in: key)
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
        .glassEffect(.regular, in: Capsule())
    }

    // MARK: Quiet channels and the caught-up state

    private func quietCard(limit: Int?) -> some View {
        let channels = inbox.skimChannels
        let shown = limit.map { Array(channels.prefix($0)) } ?? channels
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Quiet channels with news").font(.headline)
                Text("^[\(channels.count) channel](inflect: true) you do not follow closely. Nothing here needs you.")
                    .font(.callout).foregroundStyle(.secondary)
            }.padding(.horizontal, 14).padding(.vertical, 11)
            ForEach(shown) { channel in
                Divider()
                Button { open(.channel(channel.id)) } label: {
                    HStack(spacing: 9) {
                        Image(systemName: channel.type == "P" ? "lock" : "number").foregroundStyle(.secondary).frame(width: 16)
                        Text(verbatim: channel.displayName.isEmpty ? channel.name : channel.displayName).fontWeight(.medium).lineLimit(1)
                        if let team = channel.teamDisplayName { Text(verbatim: team).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        Spacer(minLength: 8)
                        Text(inbox.unread(in: channel).formatted()).font(.callout.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                    }.padding(.horizontal, 14).frame(height: 38).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if shown.count < channels.count {
                Divider()
                Button("Show all \(channels.count)") { allQuiet = true }
                    .buttonStyle(.link).font(.callout.weight(.semibold)).frame(maxWidth: .infinity).frame(height: 36)
            }
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary) }
    }

    private var quietPane: some View {
        ScrollView { quietCard(limit: nil).frame(maxWidth: 620).padding(18).frame(maxWidth: .infinity) }
    }

    private var caughtUp: some View {
        ScrollView {
            VStack(spacing: 32) {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark").font(.system(size: 26, weight: .semibold)).foregroundStyle(Color.accentColor)
                        .frame(width: 64, height: 64).background(Color.accentColor.opacity(0.12), in: Circle())
                        .accessibilityHidden(true)
                    Text("You’re all caught up").font(.title2.bold()).padding(.top, 4)
                    Text("No unread direct messages, mentions, threads or followed channels.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
                    if inbox.snoozedCount > 0 { snoozedNote.padding(.top, 4) }
                }
                if !inbox.skimChannels.isEmpty { quietCard(limit: allQuiet ? nil : 5).frame(maxWidth: 620) }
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
        Task {
            guard let restored = await inbox.undoLastRead() else { return }
            if let filter = selection.filter, filter != restored.kind { selection.filter = nil }
            selection.focusedID = restored.id
            endEditing()
        }
    }
    private func send(_ item: InboxItem, key: String, rootID: String?, read: Bool) {
        let text = store.draftText(in: key)
        Task { await inbox.reply(text, to: item, markRead: read, draftKey: key, threadRootID: rootID) }
    }

    private func consumeExternalFocus() {
        guard receivesExternalFocus, let id = inbox.focusedItemID, inbox.items.contains(where: { $0.id == id }) else { return }
        if let filter = selection.filter, !inbox.items.contains(where: { $0.id == id && $0.kind == filter }) { selection.filter = nil }
        selection.focusedID = id
        inbox.focusedItemID = nil
    }

    private func beginEditing(_ item: InboxItem) {
        showQuiet = false
        selection.focusedID = item.id
        focusRequest += 1
        editingID = item.id
    }
    private func endEditing() {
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
            showQuiet = false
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
        switch self { case .direct: "Direct"; case .following: "Following"; case .thread: "Threads"; case .mentions: "Mentions" }
    }
}
