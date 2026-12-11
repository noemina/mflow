import MFlowCore
import SwiftUI

struct ChannelThread: View {
    let store: ChatStore
    let channel: MMChannel
    let rootID: String
    var close: (() -> Void)? = nil
    var embedded = false
    @Environment(\.controlActiveState) private var windowState
    @Environment(\.isEnabled) private var enabled
    @State private var bottomVisible = false
    @State private var nearBottom = false
    @State private var showNewReplies = false
    @State private var scrollToReplyID: String?
    @State private var posts: [MMPost] = []
    @State private var sending = false
    @State private var loading = true
    @State private var loadedLatest = false
    @State private var followTeam: String?
    @State private var followError: String?
    @State private var updatingFollow = false
    @State private var errorText: String?

    private var key: String { channel.id + ":" + rootID }
    private var windowTitle: String {
        let conversation = (channel.isDM ? "" : "#") + channel.workspaceTitle
        let title = "Thread in " + conversation
        guard let root = posts.first(where: { $0.id == rootID }),
              let line = root.message.split(whereSeparator: \.isNewline).first, !line.isEmpty else { return title }
        return title + " — " + String(line.prefix(72))
    }

    @ViewBuilder
    var body: some View {
        if close == nil && !embedded {
            content.navigationTitle(windowTitle)
        } else {
            content
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Thread").font(.headline)
                    Text(verbatim: (channel.isDM ? "" : "# ") + channel.workspaceTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button(isFollowing ? "Stop following this thread" : "Follow this thread", systemImage: isFollowing ? "bell.fill" : "bell") {
                    Task { await toggleFollow() }
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(isFollowing ? Color.accentColor : .secondary)
                .disabled(updatingFollow || followTeam == nil || store.isOffline)
                .help(isFollowing ? "Following this thread. Click to stop." : "Follow this thread")
                if close != nil || embedded {
                    OpenConversationWindowButton(route: .thread(channelID: channel.id, rootID: rootID), afterOpen: close)
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                if let close {
                    Button("Close thread", systemImage: "xmark", action: close).labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }.padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            if let followError {
                HStack {
                    Text(followError)
                    Button("Retry") { Task { await verifyFollow() } }
                }.foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 6)
            }
            if let errorText { Text(errorText).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 6) }
            if loading && posts.isEmpty { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).safeAreaInset(edge: .bottom, spacing: 0) { composer } }
            else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(posts) { post in
                                HStack(alignment: .top, spacing: 7) {
                                    let name = store.users[post.userID]?.displayName ?? "Member"
                                    WorkspaceAvatar(name: name, id: post.userID, size: 26, user: post.userID)
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack { Text(verbatim: name).fontWeight(.semibold); Text(post.createdAt, style: .time).font(.caption2).foregroundStyle(.secondary) }
                                        if !post.message.isEmpty { ChannelMarkdown(text: post.message) }
                                        if !post.fileIDs.isEmpty || !post.files.isEmpty { PostAttachments(post: post, context: posts, store: store.attachments) }
                                    }
                                }.contextMenu { CopyMessageLink(channel: channel, postID: post.id) }
                                .id(post.id)
                                if post.id == rootID {
                                    HStack(spacing: 8) {
                                        Text("^[\(max(0, posts.count - 1)) reply](inflect: true)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                        Rectangle().fill(.quaternary).frame(height: 1)
                                    }
                                }
                            }
                            Color.clear.frame(height: 2).id("thread-bottom")
                                .onScrollVisibilityChange { bottomVisible = $0 }
                        }.padding(14)
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) { composer }
                    .onScrollGeometryChange(for: Bool.self, of: { geometry in
                        geometry.contentSize.height - geometry.visibleRect.maxY < 85
                    }) { _, atBottom in
                        nearBottom = atBottom
                        if atBottom { showNewReplies = false }
                    }
                    .onChange(of: scrollToReplyID) { _, _ in
                        proxy.scrollTo("thread-bottom", anchor: .bottom)
                    }
                    .overlay(alignment: .bottom) {
                        if showNewReplies {
                            Button("New replies ↓") { proxy.scrollTo("thread-bottom", anchor: .bottom) }
                                .buttonStyle(.borderedProminent).padding(8)
                        }
                    }
                }
            }
        }.onAppear { store.openedThread(rootID, in: channel.id) }
            .task(id: store.revision(in: channel.id)) { await refresh() }
            .task(id: visibleLatestReply?.id) {
                guard let latest = visibleLatestReply else { return }
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                guard visibleLatestReply?.id == latest.id else { return }
                await store.inbox.viewedLatest(channel: channel, rootID: rootID, through: latest.createdAt)
            }
            .task(id: FollowRequest(root: rootID, user: store.user?.id, inboxUser: store.inbox.snapshot.userID,
                                    offline: store.isOffline, revision: store.threadFollowRevision)) {
                await verifyFollow()
            }
            .attachmentDropTarget(store: store.attachments, key: key)
    }
    private var composer: some View {
        ChannelComposer(store: store, key: key, channelID: channel.id, rootID: rootID, placeholder: "Reply in thread…",
                        text: Binding(get: { store.draftText(in: key) }, set: { store.setDraftText($0, in: key) }),
                        isSending: sending || store.isSubmittingDraft(key), send: submit)
            .padding(.horizontal, 10).padding(.bottom, 10).padding(.top, 6)
    }
    private var visibleLatestReply: MMPost? {
        guard windowState == .key, enabled, bottomVisible, loadedLatest, !store.isOffline, errorText == nil,
              followTeam != nil, isFollowing else { return nil }
        return posts.last
    }
    private struct FollowRequest: Equatable {
        let root: String
        let user: String?
        let inboxUser: String
        let offline: Bool
        let revision: Int
    }

    private var isFollowing: Bool { store.inbox.isFollowing(thread: rootID) }

    private func verifyFollow() async {
        followTeam = nil
        followError = nil
        do { followTeam = try await store.refreshThreadMembership(rootID, in: channel) }
        catch { if !Task.isCancelled { followError = error.localizedDescription } }
    }
    private func refresh() async {
        guard let client = store.client else { return }
        if posts.isEmpty {
            posts = store.cachedThread(rootID, in: channel.id)
        }
        do {
            let fetched = try await client.thread(rootID)
            try Task.checkCancellation()
            guard store.client === client else { return }
            let refreshed = fetched.filter { $0.channelID == channel.id }
            if let prior = posts.last, let latest = refreshed.last,
               (prior.createdAt, prior.id) < (latest.createdAt, latest.id) {
                // Use the scroll position before the appended replies change the content height.
                if nearBottom || bottomVisible { scrollToReplyID = latest.id }
                else { showNewReplies = true }
            }
            posts = refreshed
            try store.retainThread(refreshed, rootID: rootID, in: channel.id)
            loadedLatest = true
            await store.resolveAuthors(posts)
            errorText = nil
        } catch { if !Task.isCancelled { errorText = error.localizedDescription } }
        if !Task.isCancelled { loading = false }
    }
    private func submit() async {
        guard !sending else { return }
        let text = store.draftText(in: key); sending = true
        defer { sending = false }
        do {
            _ = try await store.post(text: text, channelID: channel.id, rootID: rootID, stagingKey: key)
            await refresh()
        } catch { errorText = error.localizedDescription }
    }
    private func toggleFollow() async {
        guard !updatingFollow, let client = store.client, let me = store.user, let followTeam else { return }
        let next = !isFollowing
        updatingFollow = true
        defer { updatingFollow = false }
        do {
            try await client.setThreadFollowing(next, rootID: rootID, teamID: followTeam, userID: me.id)
            guard store.client === client else { return }
            await verifyFollow()
            guard store.client === client else { return }
            await store.inbox.refresh(client: client, user: me, channels: store.channels)
        } catch { if store.client === client { followError = error.localizedDescription } }
    }
}
