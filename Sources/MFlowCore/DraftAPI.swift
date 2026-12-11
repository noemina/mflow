import Foundation

public struct MMDraft: Codable, Equatable, Sendable {
    public let userID: String
    public let channelID: String
    public let rootID: String
    public var message: String
    public var fileIDs: [String] { attachedIDs ?? [] }
    public var files: [MMFile] { metadata?.files ?? [] }
    public let updatedAt: Int64

    private var attachedIDs: [String]?
    private var metadata: Metadata?
    private let type: String?
    private let props: [String: MMJSONValue]?
    private let priority: [String: MMJSONValue]?
    private struct Metadata: Codable, Equatable, Sendable { let files: [MMFile]? }

    enum CodingKeys: String, CodingKey {
        case userID = "user_id", channelID = "channel_id", rootID = "root_id", message
        case attachedIDs = "file_ids", metadata, updatedAt = "update_at", type, props, priority
    }

    public init(userID: String, channelID: String, rootID: String) {
        self.userID = userID
        self.channelID = channelID
        self.rootID = rootID
        self.message = ""
        self.updatedAt = 0
        self.type = nil
        self.props = nil
        self.priority = nil
    }

    public func editing(text: String, fileIDs: [String]) -> Self {
        var edit = self
        edit.message = text
        edit.attachedIDs = fileIDs
        edit.metadata = nil  // Previews and file info come from the server.
        return edit
    }

    // The server can regenerate attachment previews between reads of the same edit.
    public var revision: Self {
        var result = self
        result.metadata = nil
        return result
    }

    public var hasPostOptions: Bool {
        !(type ?? "").isEmpty || props?.isEmpty == false || priority?.isEmpty == false
    }

    public var key: String { rootID.isEmpty ? channelID : channelID + ":" + rootID }
}

extension MattermostClient {
    public func draftSyncEnabled(userID: String) async throws -> Bool {
        struct Preference: Decodable { let category, name, value: String }
        let preferences: [Preference] = try await get(["users", userID, "preferences"])
        let preference = preferences.first { $0.category == "advanced_settings" && $0.name == "sync_drafts" }
        return preference.map { $0.value.lowercased() == "true" } ?? true
    }

    public func drafts(userID: String, teamID: String) async throws -> [MMDraft] {
        // Mattermost may return JSON null for a team without any drafts.
        let drafts: [MMDraft]? = try await get(["users", userID, "teams", teamID, "drafts"])
        return drafts ?? []
    }

    public func upsertDraft(_ draft: MMDraft) async throws -> MMDraft {
        let data = try await request(["drafts"], method: "POST", body: JSONEncoder().encode(draft))
        let saved = try decode(MMDraft.self, from: data)
        guard saved.userID == draft.userID, saved.key == draft.key else { throw MattermostError.invalidResponse }
        return saved
    }

    public func deleteDraft(userID: String, channelID: String, rootID: String) async throws {
        var path = ["users", userID, "channels", channelID, "drafts"]
        if !rootID.isEmpty { path.append(rootID) }
        _ = try await request(path, method: "DELETE")
    }
}
