import AppKit
import MFlowCore
import SwiftUI

struct ChannelScreen: View {
    let store: ChatStore
    let channel: MMChannel
    let independent: Bool
    var embedded = false
    var targetPostID: String?
    var inspectedThread: Binding<String?>?
    let showFiles: () -> Void

    @State private var localPosts: [MMPost] = []
    @State private var localCanPage = false
    @State private var loading = false
    @State private var sending = false
    @State private var localThreadID: String?
    private var thread: Binding<String?> { inspectedThread ?? $localThreadID }
    @State private var showPins = false
    @State private var search = false
    @State private var searchTerm = ""
    @State private var results: [MMPost] = []
    @State private var searching = false
    @State private var searchFailure: String?
    @State private var savedIDs: Set<String> = []
    @State private var editPost: MMPost?
    @State private var deletePost: MMPost?
    @State private var pins: [MMPost] = []
    @State private var memberCount: Int?
    @State private var selectedAnchor: String?
    @State private var presentationError: String?
    @State private var revision = 0
    @State private var independentAnchor: String?
    @Environment(\.controlActiveState) private var windowState
    @Environment(\.isEnabled) private var enabled
    @State private var bottomVisible = false
    @State private var loadedIndependentTimeline = false
    @State private var firstUnreadBoundary: Date?
    @State private var positioned = false
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    @State private var reachedHistoryEnd = false
    @State private var loadingNewer = false
    @State private var nearBottom = true
    @State private var showNew = false

    private var posts: [MMPost] { independent ? localPosts : store.posts }
    private var draftKey: String { channel.id }
    private var title: String { (channel.isDM ? "" : "# ") + channel.workspaceTitle }
    private var reloadID: String { "\(store.revision(in: channel.id))-\(revision)" }
    private var viewingHistory: Bool { independent ? independentAnchor != nil : store.isViewingHistory }
    private var hasLatestPosts: Bool { !viewingHistory && (independent ? loadedIndependentTimeline : store.hasLoadedTimeline) }
    private var readBoundary: Date? { firstUnreadBoundary ?? store.inbox.memberships[channel.id]?.lastViewedAt }
    private var readyToPosition: Bool {
        let loaded = independent ? loadedIndependentTimeline : store.hasLoadedTimeline
        return (loaded || viewingHistory) &&
            (readBoundary != nil || store.inbox.snapshot.hasLoadedMemberships || store.isOffline || store.inbox.lastRefreshFailed)
    }

    var body: some View {
        GeometryReader { geometry in
            if (thread.wrappedValue != nil || showPins) && geometry.size.width < 600 {
                inspectorContent
            } else {
                HSplitView {
                    channelBody.frame(minWidth: 285, maxWidth: .infinity)
                    if thread.wrappedValue != nil || showPins {
                        inspectorContent.frame(minWidth: 240, idealWidth: 310, maxWidth: 420)
                    }
                }
            }
        }

        .onChange(of: store.inbox.memberships[channel.id]?.lastViewedAt, initial: true) { _, date in
            if firstUnreadBoundary == nil || store.inbox.snapshot.keptUnread?.contains(channel.id) == true { firstUnreadBoundary = date }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .toolbar {
            if !channel.isDM {
                ToolbarItem { FollowLevelPicker(store: store.inbox, channel: channel).labelStyle(.iconOnly) }
            }
            ToolbarItem { Button("Search", systemImage: "magnifyingglass") { search.toggle() }.keyboardShortcut("f").help("Search in conversation") }
            ToolbarItem { Button("Pinned Messages", systemImage: showPins ? "pin.fill" : "pin") { thread.wrappedValue = nil; showPins.toggle() }.help("Pinned messages") }
            ToolbarItem { Button("Files", systemImage: "paperclip", action: showFiles).help("Files in this conversation") }
            ToolbarItem {
                Menu("Read Status", systemImage: "envelope") {
                    MarkMessageUnreadButton(store: store, channel: channel)
                    Button("Mark Conversation as Read", systemImage: "envelope.open") {
                        Task { await store.inbox.markRead(channel: channel, through: channel.lastPostAt) }
                    }.disabled(store.isOffline)
                }.help("Change conversation read status")
            }
            if !independent || embedded {
                ToolbarItem { OpenConversationWindowButton(route: .channel(channel.id)).labelStyle(.iconOnly) }
            }
        }
        .task(id: reloadID) {
            if independent { await refreshIndependent() }
        }
        .onReceive(store.sentPosts) { post in
            guard independent, independentAnchor == nil, post.channelID == channel.id else { return }
            localPosts = store.merged(localPosts, [post])
        }
        .task { await loadSavedIDs() }
        .task {
            if !channel.isDM { memberCount = try? await store.client?.memberCount(in: channel.id) }
        }
        .task(id: targetPostID) {
            if let targetPostID {
                positioned = true
                if independent { await navigateToPost(targetPostID) } else { selectedAnchor = targetPostID }
            }
        }
        .onChange(of: thread.wrappedValue) { _, root in if root != nil { showPins = false } }
        .sheet(item: $editPost) { EditMessageSheet(store: store, post: $0) }
        .confirmationDialog("Delete this message?", isPresented: Binding(get: { deletePost != nil }, set: { if !$0 { deletePost = nil } }),
                            presenting: deletePost) { post in
            Button("Delete", role: .destructive) { mutate { try await store.client?.deleteMessage(post.id) } }
        }
    }

    private var subtitle: Text {
        let kind: String = switch channel.type { case "D": "Direct message"; case "G": "Group message"; case "P": "Private channel"; default: "Public channel" }
        let count = memberCount.map { String(localized: "\($0) members") }
        let metadata = [kind, count, channel.teamDisplayName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        guard !channel.header.isEmpty else { return Text(verbatim: metadata) }
        let header = MessageInline.text(channel.header, size: NSFont.preferredFont(forTextStyle: .caption1).pointSize)
        return Text("\(metadata) · \(header)")
    }
    private var composerText: Binding<String> {
        Binding(get: { store.draftText(in: draftKey) }, set: { store.setDraftText($0, in: draftKey) })
    }

    @ViewBuilder private var timeline: some View {
        // Lazy rows can outlive a refresh. Keep their offsets and neighbors in the same snapshot.
        let allPosts = posts
        let timelinePosts = ThreadSummary.roots(in: allPosts)
        let firstUnreadID = UnreadMessagesDivider.firstUnread(in: timelinePosts, after: readBoundary)?.id
        let threads = ThreadSummary.summaries(in: allPosts) { store.inbox.snapshot.threads[$0]?.unreadReplies ?? 0 }
        if timelinePosts.isEmpty && ((independent && loading) || (!independent && store.isLoadingPosts)) {
            ProgressView("Loading messages…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if timelinePosts.isEmpty {
            ContentUnavailableView("No messages yet", systemImage: "bubble.left.and.bubble.right")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if independent ? localCanPage : store.canLoadOlder {
                            Button("Load older messages") {
                                let anchor = posts.first?.id
                                Task {
                                    if independent { await olderIndependent() } else { await store.loadOlder() }
                                    if let anchor { reader.scrollTo(anchor, anchor: .top) }
                                }
                            }.buttonStyle(.borderless).frame(maxWidth: .infinity).padding(.vertical, 12)
                        }
                        ForEach(Array(timelinePosts.enumerated()), id: \.element.id) { index, post in
                            let prior = index > 0 ? timelinePosts[index - 1] : nil
                            let day = prior.map { !Calendar.current.isDate($0.createdAt, inSameDayAs: post.createdAt) } ?? true
                            let unread = post.id == firstUnreadID
                            let grouped = !day && !unread && prior?.userID == post.userID &&
                                post.createdAt.timeIntervalSince(prior?.createdAt ?? .distantPast) < 300
                            VStack(alignment: .leading, spacing: 0) {
                                if unread { UnreadMessagesDivider() }
                                if day { dayPill(post.createdAt) }
                                ChannelMessageRow(post: post, channel: channel, context: allPosts, store: store, grouped: grouped,
                                                  saved: savedIDs.contains(post.id), thread: threads[post.id],
                                                  threadOpen: thread.wrappedValue == post.id, openThread: { showPins = false; thread.wrappedValue = post.rootID.isEmpty ? post.id : post.rootID },
                                                  react: { name, add in react(name, add: add, post: post) },
                                                  save: { toggleSave(post) }, pin: { togglePin(post) },
                                                  edit: { editPost = post },
                                                  delete: { deletePost = post })
                            }.id(post.id)
                        }
                        Color.clear.frame(height: 8).id("timeline-bottom")
                            .onScrollVisibilityChange { bottomVisible = $0 }
                        if viewingHistory && !reachedHistoryEnd {
                            Button("Load newer messages") { Task { await loadNewer() } }
                                .buttonStyle(.borderless).disabled(loadingNewer).padding(.bottom, 8)
                        }
                    }.scrollTargetLayout().padding(.horizontal, 8)
                        .overlay(alignment: .bottom) {
                            ConversationBottomProximity { near in nearBottom = near; if near { showNew = false } }
                        }
                }
                .scrollPosition($scrollPosition)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .onChange(of: firstUnreadID, initial: true) { _, id in
                    // A cached transcript can open at the marker while its latest page is in flight.
                    guard !readyToPosition, !positioned, targetPostID == nil else { return }
                    if let id { scrollPosition.scrollTo(id: id, anchor: .top) }
                    else { scrollPosition.scrollTo(edge: .bottom) }
                }
                .onScrollPhaseChange { _, phase in if phase == .interacting { positioned = true } }
                .task(id: readyToPosition) {
                    guard readyToPosition, !positioned, targetPostID == nil else { return }
                    await positionOnOpen()
                }
                .onChange(of: posts.last?.id, initial: true) { old, new in
                    guard new != nil else { return }
                    if let anchor = selectedAnchor, let row = timelineRow(for: anchor) {
                        reader.scrollTo(row, anchor: .center)
                        selectedAnchor = nil
                    } else if old != new, positioned, !viewingHistory, nearBottom {
                        reader.scrollTo("timeline-bottom", anchor: .bottom)
                    } else if old != new, positioned, !viewingHistory { showNew = true }
                }
                .onChange(of: selectedAnchor) { _, id in
                    if let id, let row = timelineRow(for: id) {
                        reader.scrollTo(row, anchor: .center)
                        selectedAnchor = nil
                    }
                }
                .overlay(alignment: .bottom) {
                    if showNew { Button("New messages ↓") { reader.scrollTo("timeline-bottom", anchor: .bottom) }.buttonStyle(.borderedProminent).padding(8) }
                }
            }
        }
    }
    private var channelBody: some View {
        VStack(spacing: 0) {
            if (independent && independentAnchor != nil) || (!independent && store.isViewingHistory) {
                HStack { Image(systemName: "clock.arrow.circlepath"); Text("Message history"); Spacer()
                    Button("Back to latest") {
                        Task {
                            positioned = true
                            reachedHistoryEnd = false
                            if independent { independentAnchor = nil; await refreshIndependent() }
                            else { await store.returnToLatest() }
                            selectedAnchor = ThreadSummary.roots(in: posts).last?.id
                        }
                    }
                }.padding(.horizontal).padding(.vertical, 5).background(.bar)
            }
            if let presentationError {
                HStack { Text(verbatim: presentationError); Spacer()
                    Button("Dismiss", systemImage: "xmark") { self.presentationError = nil }.labelStyle(.iconOnly)
                }.padding(8).foregroundStyle(.secondary)
            }
            if search { searchStrip }
            // The composer floats over the timeline, which scrolls underneath it.
            timeline.safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    let typing = store.typingUsers(in: channel.id)
                    if !typing.isEmpty {
                        Text(typing.joined(separator: ", ") + " typing…")
                            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 2)
                            .background(.regularMaterial, in: Capsule())
                    }
                    ChannelComposer(store: store, key: draftKey, channelID: channel.id, rootID: nil,
                                    placeholder: "Message \(title)", text: composerText,
                                    isSending: sending || store.isSubmittingDraft(draftKey), send: submit,
                                    autofocus: thread.wrappedValue == nil && !showPins,
                                    latestPosts: hasLatestPosts ? posts : [])
                }
                .padding(.horizontal, 14).padding(.bottom, 12).padding(.top, 6)
            }
        }
        .attachmentDropTarget(store: store.attachments, key: draftKey)
        .task(id: visibleLatestPost?.id) {
            guard let latest = visibleLatestPost else { return }
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard visibleLatestPost?.id == latest.id else { return }
            await store.inbox.viewedLatest(channel: channel, through: latest.createdAt)
        }
    }
    private var visibleLatestPost: MMPost? {
        guard positioned, windowState == .key, enabled, bottomVisible, hasLatestPosts, !store.isOffline else { return nil }
        return posts.last
    }
    @ViewBuilder private var inspectorContent: some View {
        if let threadID = thread.wrappedValue {
            ChannelThread(store: store, channel: channel, rootID: threadID, close: { thread.wrappedValue = nil },
                          targetReplyID: targetPostID != threadID ? targetPostID : nil)
                .id(threadID)
        } else if showPins {
            VStack(alignment: .leading) {
                HStack { Text("Pinned messages").font(.headline); Spacer(); Button("Close", systemImage: "xmark") { showPins = false }.labelStyle(.iconOnly) }.padding()
                if pins.isEmpty { ContentUnavailableView("No pinned messages", systemImage: "pin") }
                else {
                    List(pins) { post in
                        Button { Task { await navigateToPost(post.id); showPins = false } } label: {
                            CompactPost(post: post, store: store)
                        }.buttonStyle(.plain)
                    }
                }
            }
                .task(id: reloadID) { await refreshPins() }
        }
    }
    private func dayPill(_ date: Date) -> some View {
        let calendar = Calendar.current
        let label = calendar.isDateInToday(date) ? String(localized: "Today")
            : calendar.isDateInYesterday(date) ? String(localized: "Yesterday")
            : date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
        return Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule()).overlay { Capsule().strokeBorder(.quaternary) }
            .frame(maxWidth: .infinity).padding(.vertical, 8)
            .accessibilityAddTraits(.isHeader)
    }
    /// The timeline row that stands for a post. A reply is represented by its thread's first message, and its thread opens.
    private func timelineRow(for id: String) -> String? {
        guard let post = posts.first(where: { $0.id == id }) else { return nil }
        guard !post.rootID.isEmpty else { return id }
        showPins = false
        thread.wrappedValue = post.rootID
        return posts.contains { $0.id == post.rootID } ? post.rootID : nil
    }
    private var searchStrip: some View {
        VStack(spacing: 3) {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Search this conversation", text: $searchTerm).textFieldStyle(.plain)
                if searching { ProgressView().controlSize(.small) }
                Button("Close search", systemImage: "xmark.circle.fill") { search = false }.labelStyle(.iconOnly)
            }.padding(.horizontal, 14).padding(.vertical, 8)
            if let searchFailure { Text(searchFailure).foregroundStyle(.secondary).font(.caption) }
            else if !searchTerm.isEmpty && !searching && results.isEmpty { Text("No matching messages").font(.caption).padding(4) }
            if !results.isEmpty {
                ScrollView { LazyVStack(alignment: .leading) {
                    ForEach(results) { post in
                        Button { search = false; Task { await navigateToPost(post.id) } } label: { CompactPost(post: post, store: store) }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 14) }.frame(maxHeight: 190)
            }
            Divider()
        }.task(id: searchTerm) { await performSearch() }
    }
    private func performSearch() async {
        let term = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        results = []; searchFailure = nil; searching = false
        guard !term.isEmpty else { return }
        results = posts.filter { $0.message.localizedCaseInsensitiveContains(term) }.reversed()
        guard !store.isOffline, let client = store.client else { return }
        searching = true
        do {
            try await Task.sleep(for: .milliseconds(250))
            let terms = channel.isDM ? term : "in:\(channel.name) \(term)"
            let fetched = try await client.searchMessages(terms, teamID: channel.teamID.isEmpty ? nil : channel.teamID)
            try Task.checkCancellation()
            results = fetched.filter { $0.channelID == channel.id }
            await store.resolveAuthors(results)
        } catch { if !Task.isCancelled { searchFailure = error.localizedDescription } }
        if !Task.isCancelled { searching = false }
    }

    private func positionOnOpen() async {
        let rows = ThreadSummary.roots(in: posts)
        var anchor = UnreadMessagesDivider.firstUnread(in: rows, after: readBoundary)
        var fetchedContext: [MMPost] = []
        if let boundary = readBoundary, boundary.timeIntervalSince1970 > 0 {
            let hasOlder = independent ? localCanPage : store.canLoadOlder
            if hasOlder, let first = rows.first, first.createdAt > boundary,
               !store.isOffline, let client = store.client, let userID = store.user?.id {
                do {
                    let context = try await client.unreadTimeline(userID: userID, channelID: channel.id)
                    try Task.checkCancellation()
                    guard !positioned, targetPostID == nil, selectedAnchor == nil, store.client === client else { return }
                    if let firstUnread = context.first(where: { $0.rootID.isEmpty && $0.createdAt > boundary }) {
                        if !rows.contains(where: { $0.id == firstUnread.id }) {
                            if independent {
                                independentAnchor = firstUnread.id
                                localPosts = context
                                localCanPage = true
                            } else { store.showUnreadContext(context, in: channel.id) }
                            fetchedContext = context
                        }
                        anchor = firstUnread
                    }
                } catch {
                    if Task.isCancelled { return }
                }
            }
        }
        guard !Task.isCancelled, !positioned, targetPostID == nil else { return }
        positioned = true
        // Top alignment naturally stops at the bottom edge for a short unread tail.
        if let anchor { scrollPosition.scrollTo(id: anchor.id, anchor: .top) }
        else { scrollPosition.scrollTo(edge: .bottom) }
        if !fetchedContext.isEmpty { await store.resolveAuthors(fetchedContext) }
    }

    private func loadNewer() async {
        guard let client = store.client, let last = posts.last, !loadingNewer else { return }
        loadingNewer = true
        defer { loadingNewer = false }
        do {
            let page = try await client.timeline(after: last.id, in: channel.id)
            guard !Task.isCancelled, store.client === client, viewingHistory, posts.last?.id == last.id else { return }
            if independent {
                let known = Set(localPosts.map(\.id))
                localPosts += page.filter { !known.contains($0.id) }
            } else { store.appendHistory(page, after: last.id, in: channel.id) }
            reachedHistoryEnd = page.count < MattermostClient.pageSize || posts.last?.id == last.id
            await store.resolveAuthors(page)
        } catch { if !Task.isCancelled { presentationError = error.localizedDescription } }
    }

    private func navigateToPost(_ id: String) async {
        reachedHistoryEnd = false
        if posts.contains(where: { $0.id == id }) { selectedAnchor = id; return }
        if !independent { store.jump(channelID: channel.id, postID: id); return }
        independentAnchor = id
        await refreshIndependent()
        selectedAnchor = id
    }
    private func refreshIndependent() async {
        guard let client = store.client else { return }
        if localPosts.isEmpty {
            loading = true
            let cached = await store.loadCachedTimeline(in: channel.id)
            guard !Task.isCancelled, store.client === client else { return }
            localPosts = localPosts.isEmpty ? cached : store.merged(cached, localPosts)
            localCanPage = store.cachedHasOlder(in: channel.id) ?? false
        }
        defer { if !Task.isCancelled { loading = false } }
        do {
            if let anchor = independentAnchor {
                let page = try await client.context(around: anchor, in: channel.id)
                try Task.checkCancellation()
                guard independentAnchor == anchor else { return }
                // Keep pages loaded on either side when an event refreshes this historical window.
                if localPosts.contains(where: { $0.id == anchor }), let first = page.first, let last = page.last {
                    let outside = localPosts.filter { ($0.createdAt, $0.id) < (first.createdAt, first.id) ||
                        ($0.createdAt, $0.id) > (last.createdAt, last.id) }
                    localPosts = store.merged(outside, page)
                } else { localPosts = page; localCanPage = true }
            } else {
                let boundary = store.timelineBoundary(for: localPosts, in: channel.id)
                let page = try await store.latestPage(in: channel.id, using: client)
                try Task.checkCancellation()
                guard independentAnchor == nil else { return }
                localPosts = store.reconcile(page, with: localPosts, boundary: boundary)
                loadedIndependentTimeline = true
                if !page.hasOlder || !boundary.overlaps(page) { localCanPage = page.hasOlder }
            }
            await store.resolveAuthors(localPosts)
        } catch { if !Task.isCancelled { presentationError = error.localizedDescription } }
    }
    private func olderIndependent() async {
        guard let first = localPosts.first, let client = store.client, !loading else { return }
        loading = true; defer { loading = false }
        do {
            let page = try await client.postPage(in: channel.id, before: first.id)
            try Task.checkCancellation()
            guard store.client === client, store.channels.contains(where: { $0.id == channel.id }) else { return }
            if independentAnchor == nil { store.retainOlderPage(page, before: first) }
            let present = Set(localPosts.map(\.id))
            localPosts = page.posts.filter { !present.contains($0.id) } + localPosts
            localCanPage = page.hasOlder
            await store.resolveAuthors(page.posts)
        } catch { presentationError = error.localizedDescription }
    }
    private func submit() async {
        if !independent { await store.send(); return }
        guard !sending else { return }
        let text = store.draftText(in: draftKey)
        sending = true; defer { sending = false }
        do {
            _ = try await store.post(text: text, channelID: channel.id, stagingKey: draftKey)
        } catch { presentationError = error.localizedDescription }
    }
    private func refreshPins() async {
        do {
            pins = try await store.client?.pinnedMessages(channelID: channel.id) ?? []
            await store.resolveAuthors(pins)
        } catch { if !Task.isCancelled { presentationError = error.localizedDescription } }
    }
    private func loadSavedIDs() async {
        guard let client = store.client, let user = store.user else { return }
        do { let ids = try await client.savedPostIDs(userID: user.id); try Task.checkCancellation(); savedIDs = ids }
        catch { /* Saved state can be looked up when the action is used. */ }
    }
    private func toggleSave(_ post: MMPost) {
        guard let user = store.user, let client = store.client else { return }
        mutate {
            let existing = try await client.savedPostIDs(userID: user.id)
            let save = !existing.contains(post.id)
            try await client.setSaved(save, postID: post.id, userID: user.id)
            if save { savedIDs.insert(post.id) } else { savedIDs.remove(post.id) }
        }
    }
    private func togglePin(_ post: MMPost) { mutate { try await store.client?.setPinned(!post.isPinned, postID: post.id) } }
    private func react(_ name: String, add: Bool, post: MMPost) {
        guard let me = store.user else { return }
        mutate { try await store.client?.react(name, add: add, postID: post.id, userID: me.id) }
    }
    private func mutate(_ operation: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await operation()
                if !independent { await store.reloadPosts() }
                revision += 1
            } catch { presentationError = error.localizedDescription }
        }
    }
}
