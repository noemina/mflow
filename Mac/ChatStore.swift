import Foundation
import MFlowCore
import Observation

struct WorkspaceTeam: Identifiable, Equatable {
    let id: String
    let name: String
}

@MainActor
@Observable
final class ChatStore {
    let inbox = InboxStore()
    let attachments: AttachmentStore
    let avatars = AvatarStore()
    var navigation = WorkspaceDestination.inbox
    private(set) var jumpPostID: String?
    private(set) var isViewingHistory = false
    private(set) var isConnected = false
    private(set) var isOffline = false
    private(set) var contentRevision = 0
    private var channelRevisions: [String: Int] = [:]
    func revision(in channelID: String) -> Int { channelRevisions[channelID, default: 0] }
    private var confirmedMemberships = false
    private var teamReadTask: Task<Void, Error>?
    var markingTeamRead: Bool { teamReadTask != nil }
    var teamReadRequest: WorkspaceTeam?
    var teamReadStatus: String?
    private(set) var retryTeamRead: WorkspaceTeam?
    var workspaceTeams: [WorkspaceTeam] {
        let owned = channels.filter { !$0.teamID.isEmpty && !$0.isDM }
        let teams = Dictionary(owned.map { ($0.teamID, $0) }, uniquingKeysWith: { first, _ in first })
        func name(_ channel: MMChannel) -> String {
            channel.teamDisplayName ?? channel.teamSlug ?? "Team …\(channel.teamID.suffix(6))"
        }
        let byName = Dictionary(grouping: teams.values, by: name)
        return teams.map { id, channel in
            let title = name(channel)
            let ambiguous = byName[title, default: []].count > 1
            return WorkspaceTeam(id: id, name: ambiguous ? "\(title) (\(channel.teamSlug ?? id))" : title)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private(set) var queuedMessages: [QueuedMessage] = []
    var queuedCount: Int { queuedMessages.count }
    var unsentSummary: String? {
        let staged = attachments.stagingKeys.reduce(0) { $0 + attachments.staged(for: $1).count }
        let counts = [(drafts.count, "draft"), (staged, "staged file"), (queuedCount, "queued message")]
        let items = counts.filter { $0.0 > 0 }.map { count, name in "\(count) \(name)\(count == 1 ? "" : "s")" }
        return items.isEmpty ? nil : items.formatted(.list(type: .and))
    }
    var draftChannelIDs: [String] {
        let allowed = Set(channels.map(\.id))
        return Set(drafts.keys).union(attachments.stagingKeys).filter { key in
            let parts = key.split(separator: ":", maxSplits: 1)
            return parts.first.map { allowed.contains(String($0)) } == true
        }.sorted()
    }
    func setDraftText(_ text: String, in key: String) {
        guard text != draftText(in: key) else { return }
        drafts[key] = text.isEmpty ? nil : MessageDraft(text: text)
        scheduleSave()
    }
    private var submittingKeys = Set<String>()
    func isSubmittingDraft(_ key: String) -> Bool { submittingKeys.contains(key) }
    func draftText(in channelID: String) -> String { drafts[channelID]?.text ?? "" }
    private(set) var lastThreads: [String: String] = [:]
    private var history: [String: [MMPost]] = [:]
    private let keychain: SessionKeychain
    private let disk: WorkspaceDisk?
    private var started = false
    private var draining = false
    private var socket: MMLiveConnection?
    private var socketTask: Task<Void, Never>?
    private var reconcileTask: Task<Void, Never>?
    private var eventRefresh: Task<Void, Never>?
    private var reconcileAgain = false
    private var diskWrite: Task<Void, Never>?
    private var recentEvents: [String: MMPost] = [:]
    private var typingExpiry: [String: Date] = [:]
    private var lastTyping: [String: Date] = [:]
    var typingUsers: [String] {
        selectedID.map { typingUsers(in: $0) } ?? []
    }
    func typingUsers(in channelID: String) -> [String] {
        typingExpiry.compactMap { key, expires in
            guard key.hasPrefix(channelID + "/"), expires > .now,
                  let id = key.split(separator: "/").last else { return nil }
            return users[String(id)]?.displayName
        }.sorted()
    }

    init(disk: WorkspaceDisk? = nil, attachments: AttachmentStore = AttachmentStore(),
         keychain: SessionKeychain = SessionKeychain()) {
        self.keychain = keychain
        self.disk = disk
        self.attachments = attachments
        avatars.knownUser = { [weak self] id in self?.users[id] ?? self?.inbox.authors[id] }
    }

    private(set) var user: MMUser?
    private(set) var channels: [MMChannel] = []
    private(set) var selectedID: String?
    private(set) var posts: [MMPost] = []
    private(set) var users: [String: MMUser] = [:]
    private(set) var isSigningIn = false
    private(set) var isLoadingChannels = false
    private(set) var isLoadingPosts = false
    private(set) var isLoadingOlder = false
    private(set) var canLoadOlder = false
    private(set) var errorMessage: String? {
        didSet { retryTeamRead = nil }
    }

    private var drafts: [String: MessageDraft] = [:]
    private var sending: Set<String> = []
    private(set) var client: MattermostClient?
    private var selectionVersion = 0
    private var fetchingRecent = false
    private(set) var hasLoadedTimeline = false
    private let browser = BrowserSignIn()
    private var signInTask: Task<Void, Never>?

    var isSending: Bool { selectedID.map(sending.contains) ?? false }
    var draft: String {
        get { selectedID.flatMap { drafts[$0]?.text } ?? "" }
        set {
            guard let selectedID, newValue != draft else { return }
            setDraftText(newValue, in: selectedID)
        }
    }

    func signIn() {
        guard !isSigningIn, user == nil else { return }
        isSigningIn = true
        errorMessage = nil
        signInTask = Task {
            defer { isSigningIn = false; signInTask = nil }
            do {
                let token = try await browser.signIn()
                try Task.checkCancellation()
                let client = try MattermostClient(server: DesktopLogin.server, token: token)
                try await connect(client)
                if disk != nil, let user {
                    try await keychain.save(SessionCredential(account: user.id, token: token))
                    try saveNow()
                }
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        browser.cancel()
    }

    func connect(_ client: MattermostClient) async throws {
        let me = try await client.currentUser()
        try Task.checkCancellation()
        if var saved = try disk?.load(me.id) {
            saved.user = me
            apply(saved, client: client)
        } else { activate(client, user: me) }
        isOffline = false
        if started { startServices(client) }
    }

    func signOut() async {
        guard let client else { return }
        await clearSession()
        do {
            try await client.logout()
        } catch {
            if self.client == nil, !isSigningIn, (error as? MattermostError)?.isUnauthorized != true {
                errorMessage = "Signed out on this Mac. CERN could not confirm that the server session was revoked."
            }
        }
    }

    func dismissError() { errorMessage = nil }

    private func clearSession(preserveUnsent: Bool = false) async {
        teamReadTask?.cancel()
        teamReadTask = nil
        teamReadRequest = nil
        teamReadStatus = nil
        retryTeamRead = nil
        socketTask?.cancel()
        socket?.close()
        socket = nil
        reconcileTask?.cancel()
        eventRefresh?.cancel()
        eventRefresh = nil
        reconcileAgain = false
        diskWrite?.cancel()
        let keepWork = preserveUnsent && unsentSummary != nil
        let oldAccount = user?.id
        var eraseError: Error?
        client = nil
        avatars.configure(client: nil)
        if let oldAccount, let disk {
            do {
                if keepWork, let user {
                    try disk.save(WorkspaceSnapshot(user: user, drafts: drafts, outbox: queuedMessages))
                    attachments.prune(keepingChannels: [])
                } else { try disk.remove(oldAccount) }
            } catch { eraseError = error }
            if started { WorkspaceIntegration.shared.clear(account: oldAccount) }
        }
        inbox.reset()
        if disk != nil && !keepWork { attachments.purgeCurrentAccount() }
        attachments.configure(client: nil, accountID: nil)
        navigation = .inbox
        recentEvents = [:]
        history = [:]
        confirmedMemberships = false
        channelRevisions = [:]
        lastThreads = [:]
        lastTyping = [:]
        queuedMessages = []
        typingExpiry = [:]
        isConnected = false
        isOffline = false
        draining = false
        user = nil
        channels = []
        users = [:]
        drafts = [:]
        sending = []
        submittingKeys = []
        isLoadingChannels = false
        errorMessage = nil
        changeSelection(to: nil)
        if oldAccount != nil && disk != nil {
            do { try await keychain.clear() } catch { eraseError = error }
        }
        if let eraseError, user == nil { showError(eraseError) }
    }

    func select(_ channelID: String) {
        guard channels.contains(where: { $0.id == channelID }) else { return }
        navigation = .channel(channelID)
        if selectedID != channelID || isViewingHistory { changeSelection(to: channelID) }
    }

    private func changeSelection(to channelID: String?) {
        selectionVersion += 1
        selectedID = channelID
        jumpPostID = nil
        isViewingHistory = false
        posts = channelID.flatMap { history[$0] } ?? []
        fetchingRecent = false
        hasLoadedTimeline = false
        isLoadingPosts = channelID != nil && posts.isEmpty
        canLoadOlder = false
        isLoadingOlder = false
        errorMessage = nil
    }

    func navigate(_ destination: WorkspaceDestination) {
        if case .channel(let id) = destination {
            select(id)
        } else {
            navigation = destination
            if selectedID != nil { changeSelection(to: nil) }
        }
    }

    func jump(channelID: String, postID: String?) {
        select(channelID)
        guard let postID, let client, selectedID == channelID else { return }
        jumpPostID = postID
        guard !posts.contains(where: { $0.id == postID }) else { return }
        let version = selectionVersion
        isViewingHistory = true
        Task {
            do {
                let context = try await client.context(around: postID, in: channelID)
                guard version == selectionVersion, jumpPostID == postID else { return }
                posts = context
                canLoadOlder = !context.isEmpty
                isLoadingPosts = false
                attachments.ingest(context)
                await resolveAuthors(context)
            } catch { if version == selectionVersion { await report(error, from: client) } }
        }
    }

    func returnToLatest() async {
        changeSelection(to: selectedID)
        await reloadPosts()
    }

    func refresh() async {
        dismissError()
        await reloadChannels()
        await reloadPosts()
        if started { await reloadInbox() }
    }

    func requestTeamRead(_ team: WorkspaceTeam) {
        guard !isOffline, !markingTeamRead, workspaceTeams.contains(where: { $0.id == team.id }) else { return }
        teamReadRequest = team
        WorkspaceIntegration.shared.showWorkspace()
    }

    func markTeamRead(_ plan: MMTeamReadPlan, team: WorkspaceTeam, using client: MattermostClient) async {
        guard !markingTeamRead, !isOffline, self.client === client, user?.id == plan.userID,
              team.id == plan.teamID, workspaceTeams.contains(where: { $0.id == team.id }) else { return }
        dismissError()
        teamReadStatus = "Marking \(team.name) as read…"
        let collapsed = inbox.snapshot.collapsed
        let task = Task { try await client.markTeamRead(plan, collapsed: collapsed) }
        teamReadTask = task
        defer { if self.client === client { teamReadTask = nil } }
        let result = await task.result
        guard self.client === client, !task.isCancelled else { return }
        if case .success = result { inbox.discardReadUndo(forTeamID: team.id) }
        // A failed batch may already have updated some channels on the server.
        await reloadChannels()
        guard self.client === client else { return }
        await reloadInbox()
        guard self.client === client else { return }
        if case let .failure(error) = result {
            teamReadStatus = nil
            await report(error, from: client, context: "Couldn’t finish marking \(team.name) as read.")
            if self.client === client { retryTeamRead = team }
        } else {
            teamReadStatus = "\(team.name) marked as read"
        }
    }

    func reloadChannels() async {
        guard let client, let user, !isLoadingChannels else { return }
        isLoadingChannels = true
        defer { if self.client === client { isLoadingChannels = false } }
        do {
            let updated = try await client.channels(for: user.id)
            guard self.client === client, !Task.isCancelled else { return }
            let allowed = Set(updated.map(\.id))
            let lost = Set(channels.map(\.id)).subtracting(allowed)
            if !lost.isEmpty {
                for channel in lost {
                    if started { WorkspaceIntegration.shared.removeChannelFromIndex(channel, account: user.id) }
                }
                lastThreads = lastThreads.filter { allowed.contains($0.key) }
            }
            attachments.prune(keepingChannels: allowed)
            confirmedMemberships = true
            channels = updated
            isOffline = false
            history = history.filter { allowed.contains($0.key) }
            if let selectedID, !allowed.contains(selectedID) {
                navigate(.inbox)
            } else if !started, selectedID == nil {
                changeSelection(to: updated.first?.id)
            }
            scheduleSave()
        } catch { await report(error, from: client) }
    }

    func reloadPosts() async {
        guard let client, let id = selectedID, !isViewingHistory, !fetchingRecent else { return }
        let version = selectionVersion
        let existingIDs = Set(posts.map(\.id))
        fetchingRecent = true
        defer {
            if selectionVersion == version { fetchingRecent = false; isLoadingPosts = false }
        }
        do {
            let page = try await client.postPage(in: id)
            guard selectionVersion == version, !isViewingHistory, !Task.isCancelled else { return }

            // Replace the refreshed range to reflect edits and deletions. If a busy
            // channel moved by a whole page while asleep, start a contiguous window.
            let recent = page.posts
            let overlaps = !existingIDs.isDisjoint(with: recent.map(\.id))
            let previous = posts.filter { post in
                if page.hasOlder && overlaps, let oldest = recent.first,
                   (post.createdAt, post.id) < (oldest.createdAt, oldest.id) {
                    return true
                }
                // A successful concurrent send may be newer than this snapshot.
                return !existingIDs.contains(post.id) && recent.last.map { post.createdAt >= $0.createdAt } != false
            }
            if !hasLoadedTimeline || !page.hasOlder || !overlaps { canLoadOlder = page.hasOlder }
            hasLoadedTimeline = true
            posts = merged(previous, recent)
            retainPosts(posts, in: id)
            isLoadingPosts = false
            await loadAuthors(of: recent, client: client)
        } catch { if selectionVersion == version { await report(error, from: client) } }
    }

    func loadOlder() async {
        guard let client, let id = selectedID, let first = posts.first, canLoadOlder, !isLoadingOlder else { return }
        let version = selectionVersion
        isLoadingOlder = true
        defer { if selectionVersion == version { isLoadingOlder = false } }
        do {
            let page = try await client.postPage(in: id, before: first.id)
            guard selectionVersion == version, posts.contains(where: { $0.id == first.id }), !Task.isCancelled else { return }
            posts = merged(posts, page.posts)
            if !isViewingHistory { retainPosts(posts, in: id) }
            attachments.ingest(page.posts)
            canLoadOlder = page.hasOlder
            await loadAuthors(of: page.posts, client: client)
        } catch { if selectionVersion == version { await report(error, from: client) } }
    }

    func send() async {
        guard let client, let id = selectedID, !sending.contains(id) else { return }
        let submitted = drafts[id] ?? MessageDraft(text: "")
        let files = attachments.staged(for: id)
        guard !submitted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty else { return }
        sending.insert(id)
        defer { if self.client === client { sending.remove(id) } }
        errorMessage = nil
        do {
            _ = try await submit(text: submitted.text, channelID: id, rootID: nil, key: id, id: submitted.pendingID)
            guard self.client === client else { return }
            if drafts[id]?.pendingID == submitted.pendingID { drafts.removeValue(forKey: id) }
            scheduleSave()
        } catch {
            let name = channels.first(where: { $0.id == id })?.displayName ?? "the conversation"
            await report(error, from: client, context: "Send to \(name) was not confirmed. Check the conversation before retrying.")
        }
    }

    func post(text: String, channelID: String, rootID: String? = nil, stagingKey: String? = nil) async throws -> MMPost {
        try await submit(text: text, channelID: channelID, rootID: rootID, key: stagingKey, id: UUID().uuidString)
    }

    func submit(text: String, channelID: String, rootID: String?, key: String?, id: String) async throws -> MMPost {
        guard let client, let user else { throw MattermostError.invalidToken }
        if let key, !submittingKeys.insert(key).inserted { throw TransferFailure("This draft is already being sent.") }
        defer { if let key, self.client === client { submittingKeys.remove(key) } }
        let files = key.map { attachments.staged(for: $0) } ?? []
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty else { throw MattermostError.emptyMessage }
        if isOffline, disk != nil {
            return try enqueue(text: text, channelID: channelID, rootID: rootID, key: key, id: id,
                               userID: user.id, files: files, uploaded: [])
        }
        var uploaded: [String] = []
        do {
            if !files.isEmpty { uploaded = try await attachments.uploadStaged(files, in: channelID) }
            guard self.client === client else { throw CancellationError() }
            let post = try await client.send(text, in: channelID, pendingPostID: id, rootID: rootID, fileIDs: uploaded)
            guard self.client === client else { throw CancellationError() }
            if let key { attachments.removeStaged(files, for: key) }
            didSend(post)
            return post
        } catch let failure as URLError where disk != nil && self.client === client &&
                    [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(failure.code) {
            isOffline = true
            return try enqueue(text: text, channelID: channelID, rootID: rootID, key: key, id: id,
                               userID: user.id, files: files, uploaded: uploaded)
        }
    }

    private func enqueue(text: String, channelID: String, rootID: String?, key: String?, id: String,
                         userID: String, files: [StagedAttachment], uploaded: [String]) throws -> MMPost {
        let entry = QueuedMessage(id: id, channelID: channelID, rootID: rootID, text: text, files: files, uploadedIDs: uploaded)
        if !queuedMessages.contains(where: { $0.id == id }) { queuedMessages.append(entry) }
        do { try saveNow() } catch { queuedMessages.removeAll { $0.id == id }; throw error }
        if let key { attachments.detachStaged(files, for: key) }
        return MMPost(pendingID: id, channelID: channelID, userID: userID, message: text, rootID: rootID, createdAt: .now)
    }

    private func didSend(_ post: MMPost) {
        if selectedID == post.channelID && !isViewingHistory { posts = merged(posts, [post]) }
        retainPosts(merged(history[post.channelID] ?? [], [post]), in: post.channelID)
        if started { channelRevisions[post.channelID, default: 0] += 1; contentRevision += 1 }
    }

    func resolveAuthors(_ page: [MMPost]) async {
        guard let client else { return }
        await loadAuthors(of: page, client: client)
    }

    func openedThread(_ rootID: String, in channelID: String) {
        guard lastThreads[channelID] != rootID else { return }
        lastThreads[channelID] = rootID
        scheduleSave()
        if started { WorkspaceIntegration.shared.update(self) }
    }

    func cachedPosts(in channelID: String) -> [MMPost] { history[channelID] ?? [] }
    func showError(_ error: Error) { errorMessage = error.localizedDescription }

    private func loadAuthors(of page: [MMPost], client: MattermostClient) async {
        let missing = Set(page.map(\.userID)).subtracting(users.keys).filter { !$0.isEmpty }
        guard !missing.isEmpty else { return }
        do {
            let authors = try await client.users(ids: Array(missing))
            guard self.client === client else { return }
            users.merge(authors) { _, new in new }
        } catch {
            // Missing names can be retried on the next refresh without hiding messages.
            if (error as? MattermostError)?.isUnauthorized == true { await report(error, from: client) }
        }
    }

    private func merged(_ existing: [MMPost], _ incoming: [MMPost]) -> [MMPost] {
        var byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        for post in incoming { byID[post.id] = post }
        return byID.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    private func report(_ error: Error, from source: MattermostClient, context: String? = nil) async {
        guard client === source, !Task.isCancelled else { return }
        if (error as? MattermostError)?.isUnauthorized == true {
            await clearSession(preserveUnsent: true)
            guard user == nil else { return }
            errorMessage = "Your CERN Mattermost session expired. Sign in again to continue."
        } else {
            if Self.networkUnavailable(error) { isOffline = true }
            errorMessage = [context, error.localizedDescription].compactMap { $0 }.joined(separator: " ")
        }
    }
}

enum WorkspaceDestination: Hashable {
    case inbox, threads, files, drafts, saved, channel(String)
}

extension ChatStore {
    func start() async {
        guard !started else { return }
        started = true
        inbox.sendReply = { [weak self] text, channel, root in
            guard let self else { throw CancellationError() }
            return try await self.post(text: text, channelID: channel, rootID: root)
        }
        inbox.onChange = { [weak self] in
            guard let self, client != nil, user != nil else { return }
            scheduleSave()
            WorkspaceIntegration.shared.update(self)
        }
        guard disk != nil else { return }
        do {
            guard let credential = try await keychain.read(), self.client == nil, !isSigningIn else { return }
            let client = try MattermostClient(server: DesktopLogin.server, token: credential.token)
            if let cached = try disk?.load(credential.account) {
                apply(cached, client: client)
                startServices(client)
            } else {
                do { try await connect(client) }
                catch {
                    if (error as? MattermostError)?.isUnauthorized == true { try await keychain.clear() }
                    throw error
                }
            }
        } catch { showError(error) }
    }

    private func activate(_ client: MattermostClient, user me: MMUser) {
        if self.client !== client {
            teamReadTask?.cancel()
            teamReadTask = nil; teamReadRequest = nil; teamReadStatus = nil; retryTeamRead = nil
        }
        self.client = client
        users[me.id] = me
        user = me
        attachments.configure(client: client, accountID: me.id)
        avatars.configure(client: client)
    }

    func apply(_ state: WorkspaceSnapshot, client: MattermostClient) {
        activate(client, user: state.user)
        channels = state.channels
        isOffline = disk != nil
        lastThreads = state.lastThreads ?? [:]
        users.merge(state.users) { current, _ in current }
        history = state.history
        drafts = state.drafts
        queuedMessages = state.outbox
        if let snapshot = state.inbox { inbox.restore(snapshot) }
        for page in history.values { attachments.ingest(page) }
    }

    private func snapshot(_ user: MMUser) -> WorkspaceSnapshot {
        WorkspaceSnapshot(user: user, channels: channels, users: users, history: history,
                          drafts: drafts, outbox: queuedMessages, inbox: inbox.snapshot, lastThreads: lastThreads)
    }

    func saveNow() throws {
        diskWrite?.cancel()
        if let disk, let user { try disk.save(snapshot(user)) }
    }

    private func scheduleSave() {
        guard let disk, let user else { return }
        diskWrite?.cancel()
        diskWrite = Task {
            do {
                try await Task.sleep(for: .milliseconds(450))
                guard self.user?.id == user.id else { return }
                try await disk.saveInBackground(snapshot(user))
            } catch is CancellationError {} catch { if self.user?.id == user.id { showError(error) } }
        }
    }

    private func retainPosts(_ page: [MMPost], in channelID: String) {
        if disk != nil { history[channelID] = Array(page.suffix(400)) }
        attachments.ingest(page)
        if started, disk != nil { WorkspaceIntegration.shared.index(page, in: self) }
        scheduleSave()
    }

    private func startServices(_ client: MattermostClient) {
        socketTask?.cancel()
        socket?.close()
        reconcileTask?.cancel()
        socketTask = Task { await listen(client) }
        reconcileTask = Task {
            while self.client === client && !Task.isCancelled {
                await self.refresh()
                if !self.isOffline { await self.drainQueue() }
                do { try await Task.sleep(for: .seconds(self.isConnected ? 120 : 45)) } catch { break }
            }
        }
    }

    private func listen(_ client: MattermostClient) async {
        var retry = 1
        while self.client === client, !Task.isCancelled {
            do {
                let live = try client.openLiveConnection()
                socket = live
                defer { live.close() }
                while !Task.isCancelled {
                    let event = try await live.receive()
                    guard self.client === client, !Task.isCancelled else { return }
                    if !isConnected {
                        isConnected = true
                        isOffline = false
                        retry = 1
                        scheduleReconcile()
                        Task { await self.drainQueue() }
                    }
                    receive(event)
                }
            } catch {
                guard self.client === client, !Task.isCancelled else { return }
                isConnected = false
                if Self.networkUnavailable(error) { isOffline = true }
            }
            do { try await Task.sleep(for: .seconds(retry)) } catch { return }
            retry = min(60, retry * 2)
        }
    }

    func receive(_ event: MMLiveEvent) {
        switch event.event {
        case "typing":
            guard let channel = event.channelID, let author = event.userID, author != user?.id else { return }
            let key = channel + "/" + author
            let expiry = Date.now.addingTimeInterval(5)
            typingExpiry[key] = expiry
            Task {
                try? await Task.sleep(for: .seconds(5))
                if typingExpiry[key] == expiry { typingExpiry.removeValue(forKey: key) }
            }
        case "posted", "post_edited", "post_deleted":
            if let post = event.post, channels.contains(where: { $0.id == post.channelID }) {
                channelRevisions[post.channelID, default: 0] += 1
                let removed = event.event == "post_deleted"
                if removed {
                    if started { WorkspaceIntegration.shared.removeIndex(for: post) }
                    attachments.removeAttachments(forPostID: post.id)
                    recentEvents.removeValue(forKey: post.id)
                }
                if selectedID == post.channelID && !isViewingHistory {
                    posts = removed ? posts.filter { $0.id != post.id } : merged(posts, [post])
                }
                let prior = history[post.channelID] ?? []
                retainPosts(removed ? prior.filter { $0.id != post.id } : merged(prior, [post]), in: post.channelID)
                if event.event == "posted" && post.userID != user?.id { recentEvents[post.id] = post }
                Task { await resolveAuthors([post]) }
            }
            contentRevision += 1
            scheduleReconcile()
        case "channel_viewed", "channel_updated", "channel_member_updated", "user_added", "user_removed",
             "thread_updated", "thread_read_changed", "thread_follow_changed", "preferences_changed",
             "reaction_added", "reaction_removed", "post_unread", "channel_created", "direct_added", "group_added":
            if let id = event.channelID { channelRevisions[id, default: 0] += 1 }
            contentRevision += 1
            scheduleReconcile()
        default: break
        }
    }

    private func scheduleReconcile() {
        guard started, let session = client else { return }
        reconcileAgain = true
        guard eventRefresh == nil else { return }
        eventRefresh = Task {
            defer { if client === session { eventRefresh = nil } }
            repeat {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                guard client === session else { return }
                reconcileAgain = false
                await reloadChannels()
                await reloadInbox()
                await reloadPosts()
            } while reconcileAgain && !Task.isCancelled && client === session
        }
    }

    private func reloadInbox() async {
        guard let client, let user else { return }
        let pending = recentEvents
        recentEvents = [:]
        await inbox.refresh(client: client, user: user, channels: channels)
        guard self.client === client else { return }
        let unread = inbox.items.flatMap(\.posts)
        attachments.ingest(unread)
        await resolveAuthors(unread)
        guard self.client === client else { return }
        WorkspaceIntegration.shared.update(self)
        if inbox.lastRefreshFailed {
            recentEvents.merge(pending) { newer, _ in newer }
        }
        await WorkspaceIntegration.shared.notify(pending: Array(pending.values), store: self)
        scheduleSave()
    }

    func publishTyping(channelID: String, rootID: String? = nil) {
        guard let socket, isConnected else { return }
        let key = rootID ?? channelID
        guard lastTyping[key].map({ Date.now.timeIntervalSince($0) > 3 }) ?? true else { return }
        lastTyping[key] = .now
        Task { try? await socket.typing(channelID: channelID, rootID: rootID) }
    }

    static func networkUnavailable(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                .dnsLookupFailed, .dataNotAllowed].contains(urlError.code)
    }

    func retryQueued(_ id: String) async {
        guard let i = queuedMessages.firstIndex(where: { $0.id == id }) else { return }
        queuedMessages[i].failure = nil
        await drainQueue()
    }
    func discardQueued(_ id: String) {
        guard !draining, let i = queuedMessages.firstIndex(where: { $0.id == id }) else { return }
        let entry = queuedMessages.remove(at: i)
        attachments.discardSubmitted(entry.files)
        do { try saveNow() } catch { showError(error) }
    }

    private func drainQueue() async {
        guard !draining, let client, confirmedMemberships, !isOffline, !isLoadingChannels else { return }
        draining = true
        defer { if self.client === client { draining = false } }
        for entry in queuedMessages where entry.failure == nil {
            guard self.client === client, !Task.isCancelled,
                  let i = queuedMessages.firstIndex(where: { $0.id == entry.id }) else { return }
            guard channels.contains(where: { $0.id == entry.channelID }) else {
                queuedMessages[i].failure = "You no longer have access to this conversation."
                try? saveNow()
                continue
            }
            do {
                var ids = entry.uploadedIDs
                for file in entry.files.dropFirst(ids.count) {
                    let next = try await attachments.uploadStaged([file], in: entry.channelID)
                    guard self.client === client else { return }
                    ids.append(contentsOf: next)
                    queuedMessages[i].uploadedIDs = ids
                    try saveNow()
                }
                queuedMessages[i].failure = "Delivery is unconfirmed. Check the conversation before retrying."
                try saveNow()
                let post = try await client.send(entry.text, in: entry.channelID, pendingPostID: entry.id,
                                                  rootID: entry.rootID, fileIDs: ids)
                guard self.client === client else { return }
                queuedMessages.removeAll { $0.id == entry.id }
                try saveNow()
                attachments.discardSubmitted(entry.files)
                didSend(post)
            } catch {
                guard self.client === client else { return }
                await report(error, from: client)
                if let index = queuedMessages.firstIndex(where: { $0.id == entry.id }) {
                    if let failure = error as? URLError, [.cannotConnectToHost, .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed].contains(failure.code) {
                        queuedMessages[index].failure = nil
                    } else if !isOffline {
                        queuedMessages[index].failure = error.localizedDescription
                    }
                }
                try? saveNow()
                return
            }
        }
    }
}
