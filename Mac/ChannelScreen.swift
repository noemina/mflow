import AppKit
import MFlowCore
import SwiftUI

struct ChannelScreen: View {
    let store: ChatStore
    let channel: MMChannel
    let independent: Bool
    var targetPostID: String?
    var inspectedThread: Binding<String?>?

    @State private var localPosts: [MMPost] = []
    @State private var localCanPage = false
    @State private var loading = false
    @State private var sending = false
    @State private var localThreadID: String?
    private var thread: Binding<String?> { inspectedThread ?? $localThreadID }
    @Environment(\.conversationPanels) private var panels
    private var showPins: Bool { panels.wrappedValue.pinnedChannel == channel.id }
    @AppStorage("conversationInspectorWidth") private var inspectorWidth: Double = 360
    @GestureState private var dividerOffset: CGFloat = 0
    private var search: Bool { panels.wrappedValue.searchedChannel == channel.id }
    @State private var searchTerm = ""
    @State private var results: [MMPost] = []
    @State private var searching = false
    @State private var searchFailure: String?
    @State private var pins: [MMPost]?
    @State private var pinsError: String?
    @State private var memberCount: Int?
    @State private var selectedAnchor: String?
    @State private var expandedMembershipIDs: Set<String> = []
    @State private var presentationError: String?
    @State private var revision = 0
    @State private var independentAnchor: String?
    @Environment(\.controlActiveState) private var windowState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var enabled
    @State private var bottomVisible = false
    @State private var loadedIndependentTimeline = false
    @State private var firstUnreadBoundary: Date?
    @State private var openingMarkerID: String?
    @State private var positioned = false
    @State private var latestAtOpening: Date?
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    @State private var reachedHistoryEnd = false
    @State private var loadingNewer = false
    @State private var nearBottom = true
    @State private var showNew = false
    @State private var sentFromComposer: String?

    init(store: ChatStore, channel: MMChannel, independent: Bool,
         targetPostID: String? = nil, inspectedThread: Binding<String?>? = nil) {
        self.store = store
        self.channel = channel
        self.independent = independent
        self.targetPostID = targetPostID
        self.inspectedThread = inspectedThread
        if independent {
            let cached = store.openingTimeline(in: channel.id)
            let hasOlder = store.cachedHasOlder(in: channel.id)
            _localPosts = State(initialValue: cached ?? [])
            _localCanPage = State(initialValue: hasOlder ?? false)
            _loading = State(initialValue: cached == nil || (cached?.isEmpty == true && hasOlder != false))
        }
    }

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
            let hasInspector = thread.wrappedValue != nil || showPins
            if geometry.size.width <= 1 || geometry.size.height <= 1 {
                // AppKit asks for a fitting size before this pane has a viewport.
                // Lay out message rows once they can measure at their real line width.
                Color.clear
            } else if hasInspector && geometry.size.width < 600 {
                inspectorContent.frame(width: geometry.size.width, height: geometry.size.height)
            } else {
                // Both panes fill the same viewport. Opening a short pin list cannot change the
                // channel's height, and successive threads inherit the user's divider position.
                let maximumWidth = min(520, geometry.size.width - 286)
                let restingWidth = min(inspectorWidth, maximumWidth)
                let panelWidth = hasInspector ? min(maximumWidth, max(280, restingWidth - dividerOffset)) : 0
                HStack(spacing: 0) {
                    channelBody.frame(width: max(0, geometry.size.width - panelWidth - (hasInspector ? 1 : 0)),
                                      height: geometry.size.height)
                    if hasInspector {
                        inspectorDivider(restingWidth: restingWidth, maximumWidth: maximumWidth)
                        inspectorContent.frame(width: panelWidth, height: geometry.size.height)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }

        .onChange(of: store.inbox.memberships[channel.id]?.lastViewedAt, initial: true) { _, date in
            if firstUnreadBoundary == nil || store.inbox.snapshot.keptUnread?.contains(channel.id) == true { firstUnreadBoundary = date }
        }
        .navigationTitle(title)
        .navigationSubtitle(Text(verbatim: subtitle))
        .environment(\.messageTeamID, channel.teamID)
        .task(id: reloadID) {
            if independent { await refreshIndependent() }
        }
        .onReceive(store.sentPosts) { post in
            guard independent, independentAnchor == nil, post.channelID == channel.id else { return }
            localPosts = store.merged(localPosts, [post])
        }
        .task {
            if !channel.isDM { memberCount = try? await store.client?.memberCount(in: channel.id) }
        }
        .onChange(of: targetPostID) { old, new in
            if old != nil, new == nil, !sending {
                positioned = false
                selectedAnchor = nil
                firstUnreadBoundary = store.inbox.memberships[channel.id]?.lastViewedAt
            }
        }
        .task(id: targetPostID) {
            if let targetPostID {
                positioned = true
                if independent { await navigateToPost(targetPostID) } else { selectedAnchor = targetPostID }
            }
        }
        .onChange(of: thread.wrappedValue) { _, root in if root != nil { panels.wrappedValue.pinnedChannel = nil } }
    }

    private func inspectorDivider(restingWidth: CGFloat, maximumWidth: CGFloat) -> some View {
        Divider().overlay {
            Color.clear.frame(width: 8).contentShape(Rectangle())
                .pointerStyle(.columnResize)
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($dividerOffset) { drag, offset, _ in offset = drag.translation.width }
                    .onEnded { drag in inspectorWidth = min(maximumWidth, max(280, restingWidth - drag.translation.width)) })
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Inspector width")
        .accessibilityValue("\(Int(restingWidth)) points")
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = direction == .increment ? 20 : -20
            inspectorWidth = min(maximumWidth, max(280, restingWidth + step))
        }
        .zIndex(1)
    }

    private var subtitle: String {
        let kind: String = switch channel.type { case "D": "Direct message"; case "G": "Group message"; case "P": "Private channel"; default: "Public channel" }
        let count = memberCount.map { String(localized: "\($0) members") }
        return [kind, count, channel.teamDisplayName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
    private var composerText: Binding<String> {
        Binding(get: { store.draftText(in: draftKey) }, set: { store.setDraftText($0, in: draftKey) })
    }

    @ViewBuilder private var timeline: some View {
        // Lazy rows can outlive a refresh. Keep their offsets and neighbors in the same snapshot.
        let allPosts = posts
        let timelinePosts = ThreadSummary.roots(in: allPosts)
        let queued = viewingHistory ? [] : store.queuedPosts(in: channel.id, rootID: nil, excluding: allPosts)
        let firstUnread = UnreadMessagesDivider.firstUnread(in: timelinePosts, after: readBoundary)
        let firstUnreadID = firstUnread?.id
        let target = selectedAnchor.flatMap { id in allPosts.first { $0.id == id } }
        let targetRoot = target.flatMap { post in post.rootID.isEmpty ? post : timelinePosts.first { $0.id == post.rootID } }
        let rows = ChannelTimelineRow.rows(in: timelinePosts, firstUnreadID: firstUnreadID,
                                           expandedIDs: expandedMembershipIDs, revealing: targetRoot?.id)
        let threads = ThreadSummary.summaries(in: allPosts) { store.inbox.snapshot.threads[$0]?.unreadReplies ?? 0 }
        if timelinePosts.isEmpty && queued.isEmpty && ((independent && loading) || (!independent && store.isLoadingPosts)) {
            TranscriptLoadingView()
        } else if timelinePosts.isEmpty && queued.isEmpty {
            ContentUnavailableView("No messages yet", systemImage: "bubble.left.and.bubble.right")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if independent ? localCanPage : store.canLoadOlder {
                            Button("Load older messages") {
                                openingMarkerID = nil
                                let anchor = timelinePosts.first
                                Task {
                                    if independent { await olderIndependent() } else { await store.loadOlder() }
                                    if let anchor { reader.scrollTo(pagingAnchor(for: anchor), anchor: .top) }
                                }
                            }.buttonStyle(.borderless).frame(maxWidth: .infinity).padding(.vertical, 12)
                        }
                        ForEach(rows) { row in
                            let index = row.index
                            let post = timelinePosts[index]
                            let prior = index > 0 ? timelinePosts[index - 1] : nil
                            VStack(alignment: .leading, spacing: 0) {
                                let unread = post.id == firstUnreadID
                                let day = prior.map { !Calendar.current.isDate($0.createdAt, inSameDayAs: post.createdAt) } ?? true
                                if unread {
                                    UnreadMessagesDivider().background {
                                        if openingMarkerID == post.id {
                                            GeometryReader { geometry in
                                                let y = geometry.frame(in: .named("channel-timeline")).minY
                                                Color.clear.task(id: y) {
                                                    guard !Task.isCancelled, openingMarkerID == post.id else { return }
                                                    scrollPosition.scrollTo(y: y)
                                                    // Lazy row heights can settle over several layout passes.
                                                    // Release the position once its measured offset stops changing.
                                                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                                                    if openingMarkerID == post.id { openingMarkerID = nil }
                                                }
                                            }
                                        }
                                    }
                                }
                                if day { dayPill(post.createdAt) }
                                TimelinePostContent(row: row, expandedIDs: $expandedMembershipIDs) {
                                    let grouped = !unread && post.groups(with: prior)
                                    messageRow(post, context: allPosts, summary: threads[post.id], grouped: grouped)
                                }
                            }.id(post.id)
                        }
                        ForEach(queued) { entry in QueuedTranscriptRow(entry: entry, store: store).padding(10) }
                        Color.clear.frame(height: 8).id("timeline-bottom")
                            .onScrollVisibilityChange { bottomVisible = $0 }
                        if viewingHistory && !reachedHistoryEnd {
                            Button("Load newer messages") {
                                openingMarkerID = nil
                                Task { await loadNewer() }
                            }
                                .buttonStyle(.borderless).disabled(loadingNewer).padding(.bottom, 8)
                        }
                    }.scrollTargetLayout().coordinateSpace(name: "channel-timeline").padding(.horizontal, 8)
                        .overlay(alignment: .bottom) {
                            ConversationBottomProximity { near in nearBottom = near; if near { showNew = false } }
                        }
                }
                .scrollPosition($scrollPosition)
                // Start layout at the nearer end before aligning the unread row precisely.
                .defaultScrollAnchor(firstUnread.map { $0.createdAt <= timelinePosts[timelinePosts.count / 2].createdAt } == true
                                     ? .top : .bottom, for: .initialOffset)
                .onChange(of: firstUnreadID, initial: true) { _, id in
                    // A cached transcript can open at the marker while its latest page is in flight.
                    guard !readyToPosition, !positioned, targetPostID == nil else { return }
                    openingMarkerID = id
                    if let id { scrollPosition.scrollTo(id: id, anchor: .top) }
                    else { scrollPosition.scrollTo(edge: .bottom) }
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting {
                        positioned = true
                        openingMarkerID = nil
                    }
                }
                .task(id: readyToPosition && targetPostID == nil) {
                    guard readyToPosition, !positioned, targetPostID == nil else { return }
                    await positionOnOpen()
                }
                .onChange(of: posts.last?.id, initial: true) { old, new in
                    guard new != nil else { return }
                    if old != nil, old != new, positioned { openingMarkerID = nil }
                    guard selectedAnchor == nil else { return }
                    if old != new, positioned, !viewingHistory, nearBottom || new == sentFromComposer {
                        reader.scrollTo("timeline-bottom", anchor: .bottom)
                    } else if old != new, positioned, !viewingHistory { showNew = true }
                }
                .onChange(of: queued.last?.id, initial: true) { _, id in
                    if id != nil, sending { reader.scrollTo("timeline-bottom", anchor: .bottom) }
                }
                .onChange(of: sentFromComposer) { _, id in
                    if id != nil { reader.scrollTo("timeline-bottom", anchor: .bottom) }
                }
                .onChange(of: target?.rootID, initial: true) { _, root in
                    guard let root, !root.isEmpty else { return }
                    panels.wrappedValue.pinnedChannel = nil
                    thread.wrappedValue = root
                }
                .onChange(of: targetRoot?.id, initial: true) { _, id in
                    guard let id else { return }
                    openingMarkerID = nil
                    if targetRoot?.isMembershipNotice == true { expandedMembershipIDs.insert(id) }
                    scrollPosition.scrollTo(id: id, anchor: .center)
                    selectedAnchor = nil
                }
                .overlay(alignment: .bottom) {
                    if showNew {
                        Button("New messages ↓") {
                            openingMarkerID = nil
                            reader.scrollTo("timeline-bottom", anchor: .bottom)
                        }.buttonStyle(.borderedProminent).padding(8)
                    }
                }
            }
        }
    }
    private func messageRow(_ post: MMPost, context: [MMPost], summary: ThreadSummary?, grouped: Bool) -> some View {
        ChannelMessageRow(post: post, channel: channel, context: context, store: store, grouped: grouped,
                          thread: summary, threadOpen: thread.wrappedValue == post.id,
                          openThread: { panels.wrappedValue.pinnedChannel = nil; thread.wrappedValue = post.id })
    }

    private func pagingAnchor(for post: MMPost) -> String {
        guard post.isMembershipNotice else { return post.id }
        let roots = ThreadSummary.roots(in: posts)
        guard let index = roots.firstIndex(where: { $0.id == post.id }) else { return post.id }
        let firstUnreadID = UnreadMessagesDivider.firstUnread(in: roots, after: readBoundary)?.id
        let rows = ChannelTimelineRow.rows(in: roots, firstUnreadID: firstUnreadID, expandedIDs: expandedMembershipIDs)
        return rows.last(where: { $0.index <= index })?.id ?? post.id
    }
    private var channelBody: some View {
        VStack(spacing: 0) {
            if (independent && independentAnchor != nil) || (!independent && store.isViewingHistory) {
                HStack { Image(systemName: "clock.arrow.circlepath"); Text("Message history"); Spacer()
                    Button("Back to latest") {
                        openingMarkerID = nil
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
            if !channel.header.isEmpty {
                MessageText(source: channel.header, size: NSFont.preferredFont(forTextStyle: .caption1).pointSize)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 5)
                Divider()
            }
            if search { searchStrip }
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(TranscriptActions(store: store, refresh: {
            if !independent { await store.reloadPosts() }
            revision += 1
        }, report: { presentationError = $0 }))
        .attachmentDropTarget(store: store.attachments, key: draftKey)
        .onChange(of: hasLatestPosts, initial: true) { _, loaded in
            guard loaded else { return }
            let latestRoot = posts.last(where: { $0.rootID.isEmpty })
            latestAtOpening = latestRoot?.createdAt ?? .distantPast
            if latestRoot == nil && targetPostID == nil { positioned = true }
        }
        .onChange(of: posts.last(where: { $0.rootID.isEmpty })?.createdAt) { previous, latest in
            guard let latestAtOpening, let latest, latest > max(latestAtOpening, previous ?? .distantPast),
                  positioned, hasLatestPosts,
                  store.inbox.snapshot.keptUnread?.contains(channel.id) != true else { return }
            // Keep the opening divider while reading history. For live arrivals use the last
            // foreground read position so an inactive window shows exactly what was missed.
            if readingInForeground && nearBottom {
                firstUnreadBoundary = latest
            } else if let viewed = store.inbox.memberships[channel.id]?.lastViewedAt,
                      viewed > (readBoundary ?? .distantPast) {
                firstUnreadBoundary = viewed
            }
        }
        .task(id: visibleLatestPost?.id) {
            guard let latest = visibleLatestPost else { return }
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard visibleLatestPost?.id == latest.id else { return }
            await store.inbox.viewedLatest(channel: channel, through: latest.createdAt)
        }
    }
    private var visibleLatestPost: MMPost? {
        guard positioned, readingInForeground, hasLatestPosts, !store.isOffline,
              bottomVisible || !posts.contains(where: { $0.rootID.isEmpty }) else { return nil }
        return store.inbox.latestReadPost(in: channel, posts: posts, hasOlder: independent ? localCanPage : store.canLoadOlder,
                                          fetchedLatestID: store.latestFetchedIDs[channel.id])
    }
    private var readingInForeground: Bool { scenePhase == .active && windowState == .key && enabled }
    @ViewBuilder private var inspectorContent: some View {
        if let threadID = thread.wrappedValue {
            ChannelThread(store: store, channel: channel, rootID: threadID, close: { thread.wrappedValue = nil },
                          targetReplyID: targetPostID != threadID ? targetPostID : nil)
                .id(threadID)
        } else if showPins {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Pinned messages").font(.headline)
                    Spacer()
                    Button("Close pinned messages", systemImage: "xmark") { panels.wrappedValue.pinnedChannel = nil }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Close pinned messages")
                }.padding(.horizontal, 14).padding(.vertical, 10)
                Divider()
                if let pinsError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: pinsError).foregroundStyle(.secondary)
                        Button("Retry") { revision += 1 }
                    }.padding()
                } else if let pins {
                    if pins.isEmpty {
                        Label("No pinned messages", systemImage: "pin")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 32)
                    } else {
                        List(pins) { post in
                            Button { Task { await navigateToPost(post.id); panels.wrappedValue.pinnedChannel = nil } } label: {
                                CompactPost(post: post, store: store).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }.listStyle(.plain)
                    }
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading pinned messages")
                        .frame(maxWidth: .infinity).padding(.top, 32)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
    private var searchStrip: some View {
        VStack(spacing: 3) {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Search this conversation", text: $searchTerm).textFieldStyle(.plain)
                if searching { ProgressView().controlSize(.small) }
                Button("Close search", systemImage: "xmark.circle.fill") { panels.wrappedValue.searchedChannel = nil }.labelStyle(.iconOnly)
            }.padding(.horizontal, 14).padding(.vertical, 8)
            if let searchFailure { Text(searchFailure).foregroundStyle(.secondary).font(.caption) }
            else if !searchTerm.isEmpty && !searching && results.isEmpty { Text("No matching messages").font(.caption).padding(4) }
            if !results.isEmpty {
                ScrollView { LazyVStack(alignment: .leading) {
                    ForEach(results) { post in
                        Button { panels.wrappedValue.searchedChannel = nil; Task { await navigateToPost(post.id) } } label: { CompactPost(post: post, store: store) }.buttonStyle(.plain)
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
        latestAtOpening = rows.last?.createdAt ?? .distantPast
        positioned = true
        // Top alignment naturally stops at the bottom edge for a short unread tail.
        openingMarkerID = anchor?.id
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
        openingMarkerID = nil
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
            let cached = await store.loadCachedTimeline(in: channel.id)
            guard !Task.isCancelled, store.client === client else { return }
            localPosts = localPosts.isEmpty ? cached : store.merged(cached, localPosts)
            let hasOlder = store.cachedHasOlder(in: channel.id)
            localCanPage = hasOlder ?? false
            loading = localPosts.isEmpty && hasOlder != false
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
        guard !sending else { return }
        sending = true
        defer { sending = false }
        positioned = true
        openingMarkerID = nil
        selectedAnchor = nil
        showNew = false
        if viewingHistory {
            // Leave historical context as soon as we enqueue. A slow or failed delivery stays visible.
            reachedHistoryEnd = false
            if independent {
                independentAnchor = nil
                localPosts = []
                localCanPage = false
                loadedIndependentTimeline = false
                revision += 1
            } else {
                store.select(channel.id)
                Task { await store.reloadPosts() }
            }
        }
        scrollPosition.scrollTo(edge: .bottom)
        let sent: MMPost
        if independent {
            do { sent = try await store.post(text: store.draftText(in: draftKey), channelID: channel.id, stagingKey: draftKey) }
            catch { presentationError = error.localizedDescription; return }
        } else {
            let selection = store.selectionVersion
            guard let post = await store.send(), selection == store.selectionVersion else { return }
            sent = post
        }
        showNew = false
        sentFromComposer = sent.id
        scrollPosition.scrollTo(edge: .bottom)
    }
    private func refreshPins() async {
        pinsError = nil
        do {
            let fetched = try await store.client?.pinnedMessages(channelID: channel.id) ?? []
            try Task.checkCancellation()
            pins = fetched
            await store.resolveAuthors(fetched)
        } catch { if !Task.isCancelled { pinsError = error.localizedDescription } }
    }
}

/// A local SQLite page usually arrives before loading feedback would be useful.
private struct TranscriptLoadingView: View {
    @State private var showProgress = false

    var body: some View {
        Color.clear.overlay {
            if showProgress { ProgressView("Loading messages…") }
        }.task {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            showProgress = true
        }
    }
}
