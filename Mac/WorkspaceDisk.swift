import Foundation
import MFlowCore
import Security

struct MessageDraft: Codable, Sendable {
    let text: String
    var pendingID = UUID().uuidString
}

struct QueuedMessage: Identifiable, Codable, Sendable {
    let id: String
    let channelID: String
    let rootID: String?
    let text: String
    let files: [StagedAttachment]
    var uploadedIDs: [String]
    var failure: String?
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
}

struct SessionCredential: Codable, Sendable {
    let account: String
    let token: String
}

actor SessionKeychain {
    let service: String
    init(service: String = "com.paulgessinger.MFlow.session") { self.service = service }
    private var key: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: "mattermost.web.cern.ch"
    ] }

    func read() throws -> SessionCredential? {
        var query = key
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { throw CocoaError(.coderReadCorrupt) }
        return try JSONDecoder().decode(SessionCredential.self, from: data)
    }

    func save(_ credential: SessionCredential) throws {
        let fields: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(credential)]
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

// One serial writer keeps a quit, sign-out or overlapping refresh from restoring stale state.
final class WorkspaceDisk: Sendable {
    private let queue = DispatchQueue(label: "MFlow.workspace", qos: .utility)
    private let root: URL

    init(root: URL = URL.applicationSupportDirectory.appending(path: "MFlow/Workspaces")) { self.root = root }

    private func file(_ id: String) throws -> URL {
        guard !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else {
            throw MattermostError.invalidIdentifier
        }
        return root.appending(path: id + ".json")
    }

    func load(_ id: String) throws -> WorkspaceSnapshot? {
        try queue.sync {
            let path = try file(id)
            guard FileManager.default.fileExists(atPath: path.path) else { return nil }
            let snapshot = try JSONDecoder().decode(WorkspaceSnapshot.self, from: Data(contentsOf: path))
            guard snapshot.user.id == id else { throw CocoaError(.coderReadCorrupt) }
            return snapshot
        }
    }

    private func write(_ snapshot: WorkspaceSnapshot) throws {
        let url = try file(snapshot.user.id)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }

    func save(_ snapshot: WorkspaceSnapshot) throws {
        try queue.sync { try write(snapshot) }
    }

    @MainActor func saveInBackground(_ snapshot: WorkspaceSnapshot) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.write(snapshot) }) }
        }
    }

    func remove(_ id: String) throws {
        try queue.sync {
            let url = try file(id)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
}
