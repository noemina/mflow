import MFlowCore
import SwiftUI

struct InboxView: View {
    let store: ChatStore
    var open: (JumpRoute) -> Void
    var receivesExternalFocus = true
    @State private var selection = InboxSelection()
    @State private var editingID: String?
    @State private var focusRequest = 0
    @State private var spaceOwner = UUID()
    @FocusState private var listFocus: Bool
    @Environment(\.attachmentWindow) private var attachmentWindow
    @State private var expanded: Set<String> = []
    @State private var showSkim = false
    @State private var userScrolling = false
    @State private var pauseScrollReads = false
    @State private var visible: Set<String> = []
    @State private var wideToolbar = false

    private var inbox: InboxStore { store.inbox }
    private var filtered: [InboxItem] { selection.filtered(inbox.items) }
    private var active: InboxItem? { selection.active(inbox.items) }

    private func observedCard(_ item: InboxItem, height: CGFloat) -> some View {
        card(item)
            .id(item.id)
            .onGeometryChange(for: Int.self) { proxy in
                let frame = proxy.frame(in: .named("inbox-scroll"))
                if frame.maxY <= 0 { return -1 }
                if frame.minY >= height { return 1 }
                return 0
            } action: { position in
                if position == 0 { visible.insert(item.id) }
                else if visible.remove(item.id) != nil, position == -1, userScrolling, !pauseScrollReads, editingID != item.id {
                    Task { await inbox.markPast(item) }
                }
            }
            .onDisappear { visible.remove(item.id) }
    }

    @ViewBuilder private var emptyState: some View {
        if inbox.busy && !inbox.snapshot.hasLoadedMemberships {
            ProgressView("Loading Inbox…").padding(40).frame(maxWidth: .infinity)
        } else {
            let title = selection.filter.map { "No unread " + $0.rawValue.lowercased() } ?? "You’re all caught up"
            ContentUnavailableView(title, systemImage: "tray", description: Text("New messages that match your follow settings appear here."))
        }
    }

    private func timeline(height: CGFloat) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if filtered.isEmpty { emptyState }
                    ForEach(filtered) { item in observedCard(item, height: height) }
                    if !inbox.skimChannels.isEmpty && selection.filter == nil { skim }
                }.padding(18).frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .coordinateSpace(name: "inbox-scroll")
            .onScrollPhaseChange { _, phase in
                userScrolling = phase == .interacting || phase == .decelerating
                if phase == .interacting { pauseScrollReads = false }
            }
            .onChange(of: selection.focusedID) { _, id in
                if let id, !visible.contains(id) { reader.scrollTo(id, anchor: .top) }
            }
        }
    }
    private var layout: some View {
        GeometryReader { geo in
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    if let error = inbox.errorMessage { errorBanner(error) }
                    if let item = inbox.lastReadItem {
                        HStack {
                            Text("Marked \(item.title) read").lineLimit(1)
                            Spacer()
                            Button("Undo") { undoRead() }
                                .help("Restore unread messages (⌘Z)")
                        }
                        .font(.callout).padding(.horizontal, 14).padding(.vertical, 6)
                        .background(.bar)
                    }
                    timeline(height: geo.size.height)
                }
                if geo.size.width >= 820 {
                    Divider()
                    queue.frame(width: min(240, geo.size.width * 0.23))
                }
            }
            .onChange(of: geo.size.width >= 760, initial: true) { _, wide in wideToolbar = wide }
        }
    }
    var body: some View {
        layout
        .background {
            Color.clear.focusable().focusEffectDisabled().focused($listFocus)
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
            if listFocus || editingID != nil {
                attachmentWindow?.claimSpace(for: spaceOwner)
                let currentFiles = active?.posts.flatMap { store.attachments.files(for: $0) } ?? []
                let selectionIsInItem = currentFiles.contains { file in
                    file.id == attachmentWindow?.selectedID || file.id == attachmentWindow?.hoveredID
                }
                if !selectionIsInItem { attachmentWindow?.resetFocus() }
            }
            if let editingID, editingID != id { endEditing() }
        }
        .onChange(of: selection.filter) { _, _ in
            visible.removeAll()
        }
        .onChange(of: filtered.map(\.id)) { old, current in selection.reconcile(previous: old, current: current); consumeExternalFocus() }
        .onChange(of: inbox.focusedItemID) { _, _ in consumeExternalFocus() }
        .onKeyPress(phases: [.down]) { press in handle(press) }
        .navigationTitle("Inbox")
        .navigationSubtitle("\(inbox.totalUnread) unread in \(inbox.items.count) conversations")
        .toolbar {
            ToolbarItem {
                if wideToolbar {
                    filters.pickerStyle(.segmented).labelsHidden().fixedSize()
                } else { filters.pickerStyle(.menu) }
            }
            ToolbarItem {
                Button("Mark Inbox as Read", systemImage: "checkmark.circle") { Task { await inbox.markAllRead() } }
                    .keyboardShortcut("a", modifiers: [.shift, .command]).disabled(inbox.items.isEmpty)
            }
        }
        .sheet(isPresented: $showSkim) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Channels with new messages").font(.title2.bold())
                List(inbox.skimChannels) { channel in
                    Button { showSkim = false; open(.channel(channel.id)) } label: {
                        HStack { Label(channel.displayName, systemImage: channel.type == "P" ? "lock" : "number"); Spacer()
                            Text("\(inbox.unread(in: channel))").foregroundStyle(.secondary) }
                    }.buttonStyle(.plain)
                }
                HStack { Spacer(); Button("Done") { showSkim = false }.keyboardShortcut(.cancelAction) }
            }.padding(20).frame(minWidth: 370, minHeight: 330)
        }
    }

    private var filters: some View {
        Picker("Filter Inbox", selection: Binding(get: { selection.filter }, set: {
            selection.filter = $0
            selection.focusedID = filtered.first?.id
        })) {
            Text("All \(inbox.totalUnread)").tag(nil as InboxKind?)
            ForEach(InboxKind.allCases, id: \.self) { kind in
                Text("\(kind.rawValue) \(inbox.count(for: kind))").tag(Optional(kind))
            }
        }
    }

    private func card(_ item: InboxItem) -> some View {
        let selected = active?.id == item.id
        let collapsed = inbox.settings.collapseThreshold > 0 && item.posts.count > inbox.settings.collapseThreshold && !expanded.contains(item.id)
        let posts = collapsed ? Array(item.posts.suffix(3)) : item.posts
        return VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack { cardTitle(item); Spacer(minLength: 8); actions(item) }
                VStack(alignment: .leading, spacing: 6) { cardTitle(item); actions(item) }
            }
            if collapsed {
                Button("Show \(item.posts.count - posts.count) earlier messages") { expanded.insert(item.id) }
                    .buttonStyle(.link).font(.callout)
            }
            if let root = item.root {
                MessageInline.text(root.message).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
            }
            ForEach(posts) { post in
                let username = inbox.authors[post.userID]?.displayName ?? store.users[post.userID]?.displayName ?? "Member"
                HStack(alignment: .top, spacing: 8) {
                    WorkspaceAvatar(name: username, id: post.userID, size: 28)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: username).font(.callout.weight(.semibold))
                            Button { open(.message(channelID: post.channelID, postID: post.id)) } label: {
                                Text(post.createdAt, style: .time).font(.caption)
                            }
                            .buttonStyle(.link)
                            .accessibilityLabel("Open message from \(username) in context")
                            .help("Open this message in context")
                        }
                        if !post.message.isEmpty {
                            ChannelMarkdown(text: post.message)
                        }
                        if !post.fileIDs.isEmpty || !post.files.isEmpty {
                            PostAttachments(post: post, context: item.posts, store: store.attachments)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if selected {
                let key = item.root.map { item.channel.id + ":" + $0.id } ?? item.channel.id
                StagedAttachmentStrip(store: store.attachments, key: key)
                RemoteDraftAttachments(store: store, key: key)
                if store.draftRequiresMattermost(in: key) {
                    Text("Send this draft in Mattermost to preserve its message options.").font(.caption)
                }
                HStack {
                    InboxReplyField(text: Binding(get: { store.draftText(in: key) }, set: { store.setDraftText($0, in: key) }),
                                    placeholder: "Reply to \(item.title)…",
                                    focusRequest: editingID == item.id ? focusRequest : nil,
                                    onBegin: { editingID = item.id },
                                    onEnd: { if editingID == item.id { editingID = nil } },
                                    escape: endEditing,
                                    submit: { read in send(item, read: read) })
                    Button("Send", systemImage: "arrow.up.circle.fill") { send(item, read: false) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .disabled(store.draftRequiresMattermost(in: key) || (store.draftText(in: key).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && store.draftFileIDs(in: key).isEmpty && store.attachments.staged(for: key).isEmpty))
                        .help("Return to send · ⌘Return to send and mark read")
                }.padding(.horizontal, 12).padding(.vertical, 8)
                    .glassEffect(.regular, in: Capsule())
            }
        }
        .padding(15).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 15))
        .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.22), lineWidth: selected ? 2 : 1) }
        .contentShape(RoundedRectangle(cornerRadius: 15))
        .simultaneousGesture(TapGesture().onEnded { selection.focusedID = item.id })
        .contextMenu {
            Button(item.root == nil ? "Open first unread message" : "Open thread") { open(item.openRoute) }
            OpenConversationWindowButton(route: item.openRoute)
            Button("Reply inline") { beginEditing(item) }
            Button("Keep unread") { Task { await inbox.keepUnread(item) } }
            Button("Remind me in an hour") { Task { await inbox.remind(item) } }
        }
    }

    private func cardTitle(_ item: InboxItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if item.channel.type == "P" { Image(systemName: "lock.fill").font(.caption) }
                else if item.channel.type == "O" && item.root == nil { Image(systemName: "number").font(.caption) }
                Text(verbatim: item.title).font(.headline).lineLimit(1)
                Text(item.kind.badge).font(.caption2.weight(.semibold))
                    .foregroundStyle(item.kind == .mentions ? Color.orange : .accentColor)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background((item.kind == .mentions ? Color.orange : .accentColor).opacity(0.11), in: RoundedRectangle(cornerRadius: 4))
            }
            HStack(spacing: 3) {
                Text("\(item.unreadCount) new")
                if item.omittedCount > 0 { Text("· \(item.omittedCount) other messages left out") }
                else { Text("· since"); Text(item.since, style: .time) }
            }.font(.caption).foregroundStyle(.secondary)
        }
    }
    private func actions(_ item: InboxItem) -> some View {
        HStack(spacing: 10) {
            Button { open(item.openRoute) } label: { Image(systemName: "arrow.up.right") }.buttonStyle(.borderless)
                .help(item.root == nil ? "Open first unread message" : "Open thread")
            Button("Mark read") { Task { await inbox.markRead(item) } }.controlSize(.small)
        }
    }
    private var skim: some View {
        HStack {
            Text("\(inbox.skimChannels.count) more channels have new messages.").foregroundStyle(.secondary)
            Spacer(); Button("Skim them") { showSkim = true }.buttonStyle(.link)
        }.font(.callout).padding(12)
            .overlay { RoundedRectangle(cornerRadius: 10).stroke(.secondary.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4])) }
    }
    private var queue: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Up next").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(filtered) { item in
                    Button {
                        selection.focusedID = item.id; endEditing()
                    } label: {
                        HStack {
                            Image(systemName: item.kind.symbol).font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: item.title).lineLimit(1); Spacer()
                            Text("\(item.unreadCount)").monospacedDigit().foregroundStyle(.secondary) }
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(active?.id == item.id ? Color.accentColor.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain)
                }
                Text("Keyboard").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 12)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                    ForEach([("J / K","Next / previous"),("E","Mark read and advance"),("R","Reply inline"),("U","Keep unread"),
                             ("⌘Z","Undo mark read"),("H","Remind in an hour"),("→","Open in context"),("Space","Quick Look attachment")], id: \.0) { keys, title in
                        GridRow { Text(keys).fontWeight(.semibold); Text(title).foregroundStyle(.secondary) }
                    }
                }.font(.caption)
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func errorBanner(_ text: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange); Text(verbatim: text).lineLimit(2)
            Spacer(); Button("Dismiss", systemImage: "xmark", action: inbox.dismissError).labelStyle(.iconOnly)
        }.buttonStyle(.borderless).padding(8).background(.orange.opacity(0.09))
    }
    private func undoRead() {
        pauseScrollReads = true
        Task {
            guard let restored = await inbox.undoLastRead() else { return }
            if let filter = selection.filter, filter != restored.kind { selection.filter = nil }
            selection.focusedID = restored.id
            endEditing()
        }
    }
    private func send(_ item: InboxItem, read: Bool) {
        let key = item.root.map { item.channel.id + ":" + $0.id } ?? item.channel.id
        let text = store.draftText(in: key)
        Task { await inbox.reply(text, to: item, markRead: read, draftKey: key) }
    }

    private func consumeExternalFocus() {
        guard receivesExternalFocus, let id = inbox.focusedItemID, inbox.items.contains(where: { $0.id == id }) else { return }
        if let filter = selection.filter, !inbox.items.contains(where: { $0.id == id && $0.kind == filter }) { selection.filter = nil }
        selection.focusedID = id
        inbox.focusedItemID = nil
    }

    private func beginEditing(_ item: InboxItem) {
        selection.focusedID = item.id
        focusRequest += 1
        editingID = item.id
    }
    private func endEditing() {
        editingID = nil
        listFocus = true
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        if editingID != nil {
            if press.key == .escape { endEditing(); return .handled }
            return .ignored
        }
        if press.modifiers == .command, press.characters.lowercased() == "z", inbox.lastReadItem != nil {
            undoRead()
            return .handled
        }
        guard press.modifiers.isDisjoint(with: [.command, .control, .option]), let item = active else { return .ignored }
        let list = filtered
        switch press.characters.lowercased() {
        case "j", "k":
            guard let i = list.firstIndex(where: { $0.id == item.id }) else { return .ignored }
            let j = max(0, min(list.count-1, i + (press.characters.lowercased() == "j" ? 1 : -1)))
            if i != j { attachmentWindow?.resetFocus() }
            selection.focusedID = list[j].id
        case "e": Task { await inbox.markRead(item) }
        case "u":
            let next = selection.successor(to: item.id, in: filtered.map(\.id))
            Task {
                await inbox.keepUnread(item)
                if inbox.snapshot.keptUnread?.contains(item.id) == true, active?.id == item.id { selection.focusedID = next }
            }
        case "h": Task { await inbox.remind(item) }
        case "r": beginEditing(item)
        default:
            if press.key == .rightArrow { open(item.openRoute) }
            else if press.key == .space {
                let files = item.posts.flatMap { store.attachments.files(for: $0) }
                guard let f = InboxSelection.previewFile(in: files, hovered: attachmentWindow?.hoveredID,
                                                         selected: attachmentWindow?.selectedID) else { return .ignored }
                store.attachments.quickLook(f, among: files, in: attachmentWindow)
            } else { return .ignored }
        }
        return .handled
    }
}

private extension InboxKind {
    var badge: String {
        switch self { case .direct: "Direct message"; case .following: "Following · all messages"; case .thread: "Thread"; case .mentions: "Mention" }
    }
    var symbol: String {
        switch self { case .direct: "person.2"; case .following: "bell"; case .thread: "bubble.left.and.bubble.right"; case .mentions: "at" }
    }
}

struct InboxThreadsView: View {
    let store: ChatStore
    var openThread: (MMPost) -> Void
    var body: some View {
        List(store.inbox.followedThreads) { thread in
            Button { openThread(thread.post) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack { MessageInline.text(thread.post.message.isEmpty ? "Thread" : thread.post.message).font(.headline).lineLimit(1)
                        Spacer(); if thread.unreadReplies > 0 { Text("\(thread.unreadReplies)").bold().foregroundStyle(Color.accentColor) } }
                    Text(thread.lastReplyAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 5).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .contextMenu { OpenConversationWindowButton(route: .thread(containing: thread.post)) }
        }
        .overlay { if store.inbox.followedThreads.isEmpty { ContentUnavailableView("No followed threads", systemImage: "bubble.left.and.bubble.right") } }
        .navigationTitle("Threads")
    }
}
