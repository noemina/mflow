import MFlowCore
import SwiftUI

struct ChannelThread: View {
    let store: ChatStore
    let channel: MMChannel
    let rootID: String
    var close: (() -> Void)? = nil
    var embedded = false
    var targetReplyID: String?
    @Environment(\.controlActiveState) private var windowState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var enabled
    @State private var bottomVisible = false
    @State private var nearBottom = false
    @State private var showNewReplies = false
    @State private var scrollToReplyID: String?
    @State private var posts: [MMPost] = []
    @State private var sending = false
    @State private var loading = true
    @State private var loadedLatest = false
    @State private var positioned = false
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    @State private var checkedMembership = false
    @State private var openingReadBoundary: Date?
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
        let transcript = posts
        let queued = store.queuedPosts(in: channel.id, rootID: rootID, excluding: transcript)
        let boundary = checkedMembership ? openingReadBoundary : store.inbox.threadReadDate(rootID, in: channel.id)
        let firstUnreadID = UnreadMessagesDivider.firstUnread(in: posts, after: boundary, excluding: rootID)?.id
        let readyToPosition = checkedMembership && (loadedLatest || store.isOffline || (!loading && errorText != nil))
        return VStack(alignment: .leading, spacing: 0) {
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
            if loading && posts.isEmpty && queued.isEmpty { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(transcript.enumerated(), id: \.element.id) { index, post in
                                VStack(alignment: .leading, spacing: 0) {
                                    let unread = post.id == firstUnreadID
                                    if unread { UnreadMessagesDivider() }
                                    let grouped = !unread && index > 0 && post.groups(with: transcript[index - 1])
                                    ChannelMessageRow(post: post, channel: channel, context: transcript, store: store, grouped: grouped)
                                    if post.id == rootID {
                                        HStack(spacing: 8) {
                                            Text("^[\(max(0, transcript.count - 1)) reply](inflect: true)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                            Rectangle().fill(.quaternary).frame(height: 1)
                                        }.padding(.horizontal, 10).padding(.vertical, 7)
                                    }
                                }.id(post.id)
                            }
                            ForEach(queued) { entry in QueuedTranscriptRow(entry: entry, store: store).padding(10) }
                            Color.clear.frame(height: 8).id("thread-bottom")
                                .onScrollVisibilityChange { bottomVisible = $0 }
                        }.scrollTargetLayout().padding(.horizontal, 6)
                            .overlay(alignment: .bottom) {
                                ConversationBottomProximity { near in
                                    nearBottom = near
                                    if near { showNewReplies = false }
                                }
                            }
                    }
                    .scrollPosition($scrollPosition)
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .onChange(of: posts.first { $0.id == targetReplyID }?.id, initial: true) { _, id in
                        guard let id else { return }
                        positioned = true
                        scrollPosition.scrollTo(id: id, anchor: .center)
                    }
                    .onChange(of: firstUnreadID, initial: true) { _, id in
                        guard !readyToPosition, !positioned, targetReplyID == nil else { return }
                        if let id { scrollPosition.scrollTo(id: id, anchor: .top) }
                        else { scrollPosition.scrollTo(edge: .bottom) }
                    }
                    .onChange(of: readyToPosition, initial: true) { _, ready in
                        guard ready, !positioned, !posts.isEmpty, !posts.contains(where: { $0.id == targetReplyID }) else { return }
                        positioned = true
                        if let firstUnreadID { scrollPosition.scrollTo(id: firstUnreadID, anchor: .top) }
                        else { scrollPosition.scrollTo(edge: .bottom) }
                    }
                    .onScrollPhaseChange { _, phase in if phase == .interacting { positioned = true } }
                    .onChange(of: queued.last?.id, initial: true) { _, id in
                        if id != nil, sending { proxy.scrollTo("thread-bottom", anchor: .bottom) }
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
        }
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
            .modifier(TranscriptActions(store: store, refresh: refresh, report: { errorText = $0 }))
            .environment(\.messageTeamID, channel.teamID)
            .onAppear { store.openedThread(rootID, in: channel.id) }
            .onChange(of: store.inbox.threadReadDate(rootID, in: channel.id)) { _, date in
                if store.inbox.snapshot.keptUnread?.contains("thread-" + rootID) == true { openingReadBoundary = date }
            }
            .onReceive(store.sentPosts) { post in
                guard post.channelID == channel.id, post.rootID == rootID else { return }
                display(store.merged(posts, [post]))
            }
            .task(id: store.revision(in: channel.id)) { await refresh() }
            .task(id: visibleLatestReply?.id) {
                guard let latest = visibleLatestReply else { return }
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                guard visibleLatestReply?.id == latest.id else { return }
                store.inbox.rememberThreadRead(rootID, in: channel.id, through: latest.createdAt)
                if isFollowing { await store.inbox.viewedLatest(channel: channel, rootID: rootID, through: latest.createdAt) }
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
                        isSending: sending || store.isSubmittingDraft(key), send: submit,
                        latestPosts: loadedLatest ? posts : [])
            .padding(.horizontal, 10).padding(.bottom, 10).padding(.top, 6)
    }
    private var visibleLatestReply: MMPost? {
        guard positioned, readingInForeground, bottomVisible,
              loadedLatest, !store.isOffline, errorText == nil else { return nil }
        return posts.last
    }
    private var readingInForeground: Bool { scenePhase == .active && windowState == .key && enabled }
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
        if !Task.isCancelled, !checkedMembership {
            openingReadBoundary = store.inbox.threadReadDate(rootID, in: channel.id)
            checkedMembership = true
        }
    }
    private func refresh() async {
        guard let client = store.client else { return }
        if posts.isEmpty {
            let cached = await store.cachedThread(rootID, in: channel.id)
            guard !Task.isCancelled, store.client === client else { return }
            posts = posts.isEmpty ? cached : store.merged(cached, posts)
        }
        do {
            let known = Set(posts.map(\.id))
            let fetched = try await client.thread(rootID)
            try Task.checkCancellation()
            guard store.client === client else { return }
            let concurrent = posts.filter { !known.contains($0.id) }
            let refreshed = store.merged(concurrent, fetched.filter { $0.channelID == channel.id })
            let changed = refreshed != posts
            if changed { display(refreshed) }
            loadedLatest = true
            if changed || errorText != nil {
                try await store.retainThread(refreshed, rootID: rootID, in: channel.id)
                try Task.checkCancellation()
            }
            await store.resolveAuthors(posts)
            errorText = nil
        } catch { if !Task.isCancelled { errorText = error.localizedDescription } }
        if !Task.isCancelled { loading = false }
    }
    private func display(_ refreshed: [MMPost]) {
        if positioned, let prior = posts.last, let latest = refreshed.last,
           (prior.createdAt, prior.id) < (latest.createdAt, latest.id) {
            if nearBottom || bottomVisible {
                scrollToReplyID = latest.id
            }
            else { showNewReplies = true }
            let kept = store.inbox.snapshot.keptUnread ?? []
            if !kept.contains("thread-" + rootID), isFollowing || !kept.contains(channel.id) {
                if (nearBottom || bottomVisible) && readingInForeground {
                    openingReadBoundary = latest.createdAt
                } else {
                    let viewed = store.inbox.snapshot.threads[rootID]?.lastViewedAt
                        ?? store.inbox.threadReadDate(rootID, in: channel.id) ?? prior.createdAt
                    openingReadBoundary = max(openingReadBoundary ?? .distantPast, viewed)
                }
            }
        }
        posts = refreshed
    }
    private func submit() async {
        guard !sending else { return }
        let text = store.draftText(in: key)
        sending = true
        defer { sending = false }
        positioned = true
        showNewReplies = false
        scrollPosition.scrollTo(edge: .bottom)
        do {
            let sent = try await store.post(text: text, channelID: channel.id, rootID: rootID, stagingKey: key)
            showNewReplies = false
            scrollToReplyID = sent.id
            scrollPosition.scrollTo(edge: .bottom)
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
