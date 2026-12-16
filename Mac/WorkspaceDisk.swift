import Foundation
import MFlowCore
import os
import Security

extension Notification.Name {
    static let mflowDiscardTimelines = Notification.Name("MFlowDiscardTimelines")
}

struct MessageDraft: Codable, Sendable {
    var text: String
    var pendingID = UUID().uuidString
    var base: MMDraft?
    var fileIDs: [String] = []
    var needsSync = true

    var isEmpty: Bool { text.isEmpty && fileIDs.isEmpty }

    init(text: String) { self.text = text }

    init(remote: MMDraft) {
        text = remote.message
        base = remote
        fileIDs = remote.fileIDs
        needsSync = false
    }
}

struct QueuedMessage: Identifiable, Codable, Sendable {
    let id: String
    let channelID: String
    let rootID: String?
    let text: String
    let files: [StagedAttachment]
    var uploadedIDs: [String]
    var failure: String?
    var remoteFileIDs: [String] = []
    var unreadInboxItemID: String?
    var queuedAt: Date? = .now

    func pendingPost(userID: String) -> MMPost {
        MMPost(pendingID: id, channelID: channelID, userID: userID, message: text,
               rootID: rootID, createdAt: queuedAt ?? .now)
    }
}

struct WorkspaceSnapshot: Codable, Sendable {
    var user: MMUser
    var channels: [MMChannel] = []
    var users: [String: MMUser] = [:]
    var history: [String: [MMPost]] = [:]
    var drafts: [String: MessageDraft] = [:]
    var outbox: [QueuedMessage] = []
    var inbox: InboxSnapshot?
    var lastThreads: [String: String]?
    var historyHasOlder: [String: Bool] = [:]
    var latestFetchedIDs: [String: String] = [:]
}

struct SessionCredential: Codable, Sendable {
    let server: URL
    let account: String
    let token: String
}

actor SessionKeychain {
    let service: String
    init(service: String = "com.paulgessinger.MFlow.session") { self.service = service }
    private var key: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service
    ] }

    func read() throws -> SessionCredential? {
        var query = key
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let item = result as? [String: Any], let data = item[kSecValueData as String] as? Data,
              let host = item[kSecAttrAccount as String] as? String,
              let server = DesktopLogin.serverURL(host) else { throw CocoaError(.coderReadCorrupt) }
        // Older versions stored the host only in the Keychain account attribute.
        struct Stored: Decodable { let server: URL?; let account: String; let token: String }
        let stored = try JSONDecoder().decode(Stored.self, from: data)
        if let origin = stored.server {
            guard origin == server else { throw CocoaError(.coderReadCorrupt) }
        } else {
            UserDefaults.standard.set(server.absoluteString, forKey: "legacyWorkspaceServer")
        }
        return SessionCredential(server: server, account: stored.account, token: stored.token)
    }

    func save(_ credential: SessionCredential) throws {
        guard let host = credential.server.host else { throw URLError(.badURL) }
        let fields: [String: Any] = [kSecAttrAccount as String: host,
                                     kSecValueData as String: try JSONEncoder().encode(credential)]
        let status = SecItemUpdate(key as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            try check(SecItemAdd(key.merging(fields) { _, new in new } as CFDictionary, nil))
        } else { try check(status) }
    }

    func clear() throws {
        let status = SecItemDelete(key as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}

struct WorkspaceChanges: Sendable {
    var channels = false
    var users = false
    var inbox = false
    var lastThreads = false
    var draftKeys: Set<String> = []
    var outbox = false
    var historyChannels: Set<String> = []
    var detachedFileIDs: Set<String> = []

    var isEmpty: Bool {
        !channels && !users && !inbox && !lastThreads && draftKeys.isEmpty && !outbox
            && historyChannels.isEmpty && detachedFileIDs.isEmpty
    }

    mutating func formUnion(_ other: Self) {
        channels = channels || other.channels
        users = users || other.users
        inbox = inbox || other.inbox
        lastThreads = lastThreads || other.lastThreads
        draftKeys.formUnion(other.draftKeys)
        outbox = outbox || other.outbox
        historyChannels.formUnion(other.historyChannels)
        detachedFileIDs.formUnion(other.detachedFileIDs)
    }
}

// All access to the connection, including sign-out and background saves, is serialized on queue.
final class WorkspaceDisk: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MFlow.workspace", qos: .utility)
    private static let log = Logger(subsystem: "com.paulgessinger.MFlow", category: "ConversationOpen")
    private let root: URL
    private var connection: (account: String, database: WorkspaceDatabase)?
    private struct DecodedTimeline: Sendable {
        let account: String
        let channel: String
        let posts: [MMPost]
    }
    private let recentTimelines = OSAllocatedUnfairLock(initialState: [DecodedTimeline]())

    static let timelineCapacity = 40
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))

    func scoped(to directory: String) -> WorkspaceDisk {
        WorkspaceDisk(root: root.appending(component: directory, directoryHint: .isDirectory))
    }

    init(root: URL = URL.applicationSupportDirectory.appending(path: "MFlow/Workspaces")) {
        self.root = root
        pressure.setEventHandler { [weak self] in
            self?.discardDecodedTimelines()
            DispatchQueue.main.async { NotificationCenter.default.post(name: .mflowDiscardTimelines, object: nil) }
        }
        pressure.activate()
    }

    deinit { pressure.cancel() }

    func discardDecodedTimelines() {
        // Release the arrays outside the lock so a sidebar click never waits on deallocation.
        let discarded = recentTimelines.withLock { pages in
            let previous = pages
            pages = []
            return previous
        }
        withExtendedLifetime(discarded) {}
    }

    private func file(_ account: String) throws -> URL {
        guard !account.isEmpty, account.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else {
            throw MattermostError.invalidIdentifier
        }
        return root.appending(path: account + ".sqlite")
    }

    private func database(_ account: String) throws -> WorkspaceDatabase {
        if let connection, connection.account == account { return connection.database }
        let url = try file(account)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let db = try WorkspaceDatabase(at: url)
        connection = (account, db)
        return db
    }

    func withDatabase<T>(_ account: String, _ body: (WorkspaceDatabase) throws -> T) throws -> T {
        try queue.sync { try body(database(account)) }
    }

    @MainActor func libraryOperation<T: Sendable>(_ account: String, _ body: @escaping @Sendable (WorkspaceDatabase) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try body(self.database(account)) })
            }
        }
    }

    /// Submit in caller order. Subsequent synchronous reads and account cleanup share the same queue.
    func enqueueWrite(_ account: String, _ body: @escaping @Sendable (WorkspaceDatabase) throws -> Void,
                      onError: @escaping @MainActor @Sendable (Error) -> Void) {
        queue.async {
            do { try body(self.database(account)) }
            catch { Task { @MainActor in onError(error) } }
        }
    }

    private func withExistingDatabase<T>(_ account: String, default missing: T,
                                         _ body: (WorkspaceDatabase) throws -> T) throws -> T {
        try queue.sync {
            let url = try file(account)
            guard FileManager.default.fileExists(atPath: url.path) else { return missing }
            return try body(database(account))
        }
    }

    func load(_ account: String) throws -> WorkspaceSnapshot? {
        try withExistingDatabase(account, default: nil) { db in
            guard let user = try db.query("SELECT payload FROM account", [], { try $0.decode(MMUser.self, 0) }).first else {
                // The attachment store can open the database before the workspace's first save.
                return nil
            }
            guard user.id == account else { throw CocoaError(.coderReadCorrupt) }
            if let bytes = try? db.query("SELECT page_count * page_size FROM pragma_page_count, pragma_page_size", [], { $0.integer(0) }).first {
                Self.log.info("Workspace SQLite size: \(bytes, privacy: .public) bytes")
            }
            var state = WorkspaceSnapshot(user: user)
            state.channels = try db.ordered(.channels, as: MMChannel.self)
            state.users = try db.keyed(.users, as: MMUser.self)
            state.historyHasOlder = Dictionary(uniqueKeysWithValues: try db.query("SELECT channel, has_older FROM timelines") {
                ($0.text(0), $0.integer(1) != 0)
            })
            state.latestFetchedIDs = Dictionary(uniqueKeysWithValues: try db.query("SELECT channel, latest_fetched FROM timelines WHERE latest_fetched IS NOT NULL") {
                ($0.text(0), $0.text(1))
            })
            state.drafts = try db.keyed(.drafts, as: MessageDraft.self)
            state.outbox = try db.ordered(.outbox, as: QueuedMessage.self)
            state.inbox = try db.loadInbox()
            state.lastThreads = try db.keyed(.lastThreads, as: String.self)
            return state
        }
    }

    /// Navigation can reuse a recently decoded transcript even while another channel is saving.
    func warmHistory(_ account: String, channelID: String) -> [MMPost]? {
        recentTimelines.withLock { pages in
            guard let index = pages.lastIndex(where: { $0.account == account && $0.channel == channelID }) else { return nil }
            if index != pages.count - 1 {
                let page = pages.remove(at: index)
                pages.append(page)
            }
            return pages.last?.posts
        }
    }

    private func remember(_ posts: [MMPost], account: String, channel: String) {
        recentTimelines.withLock { pages in
            pages.removeAll { $0.account == account && $0.channel == channel }
            if pages.count >= Self.timelineCapacity { pages.removeFirst() }
            pages.append(DecodedTimeline(account: account, channel: channel, posts: posts))
        }
    }

    private func readHistory(_ account: String, channelID: String) throws -> [MMPost] {
        if let posts = warmHistory(account, channelID: channelID) { return posts }
        guard FileManager.default.fileExists(atPath: try file(account).path) else { return [] }
        let db = try database(account)
        let start = ContinuousClock.now
        let posts = try db.query("SELECT payload FROM posts WHERE channel = ? AND in_timeline = 1 ORDER BY created, id", [.text(channelID)]) {
            try $0.decode(MMPost.self, 0)
        }
        let elapsed = start.duration(to: .now)
        Self.log.debug("SQLite read and decode: \(posts.count) posts in \(elapsed.description, privacy: .public)")
        remember(posts, account: account, channel: channelID)
        return posts
    }

    func history(_ account: String, channelID: String) throws -> [MMPost] {
        try queue.sync { try readHistory(account, channelID: channelID) }
    }

    func loadHistory(_ account: String, channelID: String) async throws -> [MMPost] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async(qos: .userInitiated) {
                continuation.resume(with: Result { try self.readHistory(account, channelID: channelID) })
            }
        }
    }

    func thread(_ account: String, channelID: String, rootID: String) throws -> [MMPost] {
        try withExistingDatabase(account, default: []) { db in
            try db.query("""
                SELECT payload FROM posts WHERE channel = ? AND (id = ? OR thread = ?) ORDER BY created, id
                """, [.text(channelID), .text(rootID), .text(rootID)]) { try $0.decode(MMPost.self, 0) }
        }
    }

    @MainActor func updateCachedPost(_ post: MMPost, removed: Bool, account: String) async throws -> [TransferThread]? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    guard FileManager.default.fileExists(atPath: try self.file(account).path) else { return nil }
                    let db = try self.database(account)
                    if removed {
                        try db.execute("DELETE FROM posts WHERE id = ? AND channel = ?", [.text(post.id), .text(post.channelID)])
                    } else {
                        try db.transaction {
                            let cached = try db.query("SELECT 1 FROM posts WHERE id = ? AND channel = ?",
                                                      [.text(post.id), .text(post.channelID)]) { $0.integer(0) }
                            if !cached.isEmpty { try db.putPost(post, inTimeline: false) }
                        }
                    }
                    self.recentTimelines.withLock { $0.removeAll { $0.account == account && $0.channel == post.channelID } }
                    return try self.recentThreads(in: db, channelID: post.channelID)[post.channelID]
                })
            }
        }
    }

    func recentThreads(_ account: String, channelID: String? = nil) throws -> [String: [TransferThread]] {
        try withExistingDatabase(account, default: [:]) { db in try recentThreads(in: db, channelID: channelID) }
    }

    private func recentThreads(in db: WorkspaceDatabase, channelID: String?) throws -> [String: [TransferThread]] {
        // Prefer the root's title. A cached reply also represents a thread if its root is outside the window.
        let scope = channelID == nil ? "" : " AND channel = ?"
        let bindings = channelID.map { [SQLValue.text($0)] } ?? []
        let sql = """
            WITH activity AS (
                SELECT channel, thread, message, created, id,
                       row_number() OVER (PARTITION BY channel, thread ORDER BY created DESC, id DESC) AS reply_rank
                FROM posts WHERE thread != ''\(scope)
            ), threads AS (
                SELECT *, row_number() OVER (PARTITION BY channel ORDER BY created DESC, id DESC) AS rank
                FROM activity WHERE reply_rank = 1
            )
            SELECT threads.channel, threads.thread, coalesce(root.message, threads.message)
            FROM threads LEFT JOIN posts AS root ON root.id = threads.thread AND root.channel = threads.channel
            WHERE rank <= 20 ORDER BY threads.channel, rank
            """
        var result = [String: [TransferThread]]()
        try db.scan(sql, bindings) { row in
            let id = row.text(1), title = row.text(2)
            result[row.text(0), default: []].append(TransferThread(id: id, title: title.isEmpty ? "Thread " + id : String(title.prefix(80))))
            return true
        }
        return result
    }

    func searchPosts(_ account: String, text: String, before: Date?, limit: Int = 12,
                     excludingTimelineChannels: Set<String> = [], matching: (MMPost) -> Bool) throws -> [MMPost] {
        guard limit > 0 else { return [] }
        return try withExistingDatabase(account, default: []) { db in
            var sql = "SELECT message, payload, channel, in_timeline FROM posts"
            var bindings: [SQLValue] = []
            if let before {
                sql += " WHERE created < ?"
                bindings.append(.real(before.timeIntervalSinceReferenceDate))
            }
            sql += " ORDER BY created DESC, id DESC"
            var hits: [MMPost] = []
            try db.scan(sql, bindings) { row in
                if row.integer(3) != 0 && excludingTimelineChannels.contains(row.text(2)) { return true }
                guard text.isEmpty || row.text(0).localizedCaseInsensitiveContains(text) else { return true }
                let post = try row.decode(MMPost.self, 1)
                if matching(post) { hits.append(post) }
                return hits.count < limit
            }
            return hits
        }
    }

    // Replace all workspace state when retaining only unsent work after session expiry.
    func save(_ snapshot: WorkspaceSnapshot) throws {
        try withDatabase(snapshot.user.id) { db in
            try db.transaction {
                for table in RecordTable.allCases { try db.execute("DELETE FROM " + table.rawValue) }
                try db.execute("DELETE FROM timelines")
                try db.execute("DELETE FROM posts")
                let changes = WorkspaceChanges(channels: true, users: true, inbox: true, lastThreads: true,
                    draftKeys: Set(snapshot.drafts.keys), outbox: true, historyChannels: Set(snapshot.history.keys),
                    detachedFileIDs: Set(snapshot.outbox.flatMap { $0.files.map { $0.id.uuidString } }))
                try db.write(snapshot, changes: changes)
            }
            recentTimelines.withLock { $0.removeAll { $0.account == snapshot.user.id } }
        }
    }

    struct TimelineState: Sendable {
        let hasOlder: Bool?
        let threads: [TransferThread]?
    }

    private func timelineState(_ channel: String, in db: WorkspaceDatabase) throws -> TimelineState {
        try TimelineState(hasOlder: db.query("SELECT has_older FROM timelines WHERE channel = ?", [.text(channel)]) { $0.integer(0) != 0 }.first,
                          threads: recentThreads(in: db, channelID: channel)[channel])
    }

    @discardableResult
    func save(_ snapshot: WorkspaceSnapshot, changes: WorkspaceChanges) throws -> [String: TimelineState] {
        try queue.sync { try write(snapshot, changes: changes) }
    }

    private func write(_ snapshot: WorkspaceSnapshot, changes: WorkspaceChanges) throws -> [String: TimelineState] {
        let account = snapshot.user.id
        let db = try database(account)
        // Sparse thread rows share the 400-post budget. Reuse the decoded models
        // for only the timeline IDs the database kept, in their committed order.
        let timelines = try db.transaction {
            try db.write(snapshot, changes: changes)
            return try changes.historyChannels.map { channel in
                let byID = Dictionary((snapshot.history[channel] ?? []).suffix(400).map { ($0.id, $0) },
                                      uniquingKeysWith: { _, newer in newer })
                let ids = try db.query("SELECT id FROM posts WHERE channel = ? AND in_timeline = 1 ORDER BY created, id",
                                       [.text(channel)]) { $0.text(0) }
                return DecodedTimeline(account: account, channel: channel, posts: ids.compactMap { byID[$0] })
            }
        }
        for timeline in timelines { remember(timeline.posts, account: account, channel: timeline.channel) }
        if changes.channels {
            let allowed = Set(snapshot.channels.map(\.id))
            recentTimelines.withLock { $0.removeAll { $0.account == account && !allowed.contains($0.channel) } }
        }
        var states: [String: TimelineState] = [:]
        for channel in changes.historyChannels { states[channel] = try timelineState(channel, in: db) }
        return states
    }

    @MainActor func saveInBackground(_ snapshot: WorkspaceSnapshot, changes: WorkspaceChanges) async throws -> [String: TimelineState] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.write(snapshot, changes: changes) }) }
        }
    }

    /// Enqueue from the main actor so a subsequent edit, deletion or sign-out is ordered after this write.
    @discardableResult
    @MainActor func saveThread(_ posts: [MMPost], account: String, channelID channel: String, rootID: String,
                               pendingTimeline: WorkspaceSnapshot? = nil) async throws -> TimelineState {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    let db = try self.database(account)
                    try db.transaction {
                        if let pendingTimeline {
                            try db.write(pendingTimeline, changes: WorkspaceChanges(historyChannels: [channel]))
                        }
                        try db.saveThread(posts, channel: channel, root: rootID)
                    }
                    self.recentTimelines.withLock { $0.removeAll { $0.account == account && $0.channel == channel } }
                    return try self.timelineState(channel, in: db)
                })
            }
        }
    }

    func remove(_ account: String) throws {
        try queue.sync {
            let url = try file(account)
            if connection?.account == account { connection = nil }
            recentTimelines.withLock { $0.removeAll { $0.account == account } }
            let paths = [url.path, url.path + "-wal", url.path + "-shm", url.path + "-journal",
                         url.deletingPathExtension().appendingPathExtension("json").path]
            for path in paths where FileManager.default.fileExists(atPath: path) {
                try FileManager.default.removeItem(atPath: path)
            }
        }
    }
}
