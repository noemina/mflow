import Foundation

public struct MMCustomStatus: Codable, Hashable, Sendable {
    public let emoji: String
    public let text: String
    public let expiresAt: Date?

    private enum CodingKeys: String, CodingKey { case emoji, text, expiresAt = "expires_at", duration }

    public init(emoji: String, text: String, expiresAt: Date? = nil) {
        self.emoji = emoji
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.expiresAt = expiresAt
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        emoji = try fields.decodeIfPresent(String.self, forKey: .emoji)?.trimmingCharacters(in: CharacterSet(charactersIn: ": ")) ?? ""
        text = try fields.decodeIfPresent(String.self, forKey: .text)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let value = try fields.decodeIfPresent(String.self, forKey: .expiresAt), !value.hasPrefix("0001-"),
           try fields.decodeIfPresent(String.self, forKey: .duration) != "dont_clear" {
            expiresAt = (try? Date(value, strategy: .iso8601)) ?? (try? Date(value, strategy: .iso8601.time(includingFractionalSeconds: true)))
        } else { expiresAt = nil }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(emoji, forKey: .emoji)
        try fields.encode(text, forKey: .text)
        try fields.encodeIfPresent(expiresAt?.ISO8601Format(), forKey: .expiresAt)
    }
}

public struct MMUser: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let username: String
    private let firstName: String?
    private let lastName: String?
    public let nickname: String?
    public let email: String?
    public let position: String?
    public let isBot: Bool?
    public let roles: String?
    private let timezone: [String: String]?
    private var props: ProfileProps?

    // Mattermost nests a JSON string inside props. Ignore malformed statuses and
    // avoid retaining unrelated properties in the local profile cache.
    private struct ProfileProps: Codable, Hashable, Sendable {
        let status: MMCustomStatus?
        init(status: MMCustomStatus) { self.status = status }
        enum CodingKeys: String, CodingKey { case status = "customStatus" }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let raw = try? fields.decode(String.self, forKey: .status)
            status = raw.flatMap { try? JSONDecoder().decode(MMCustomStatus.self, from: Data($0.utf8)) }
        }
        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            if let status { try fields.encode(String(decoding: JSONEncoder().encode(status), as: UTF8.self), forKey: .status) }
        }
    }

    public func settingCustomStatus(_ status: MMCustomStatus?) -> Self {
        var copy = self
        copy.props = status.map(ProfileProps.init(status:))
        return copy
    }

    public var customStatus: MMCustomStatus? {
        guard let status = props?.status, !status.emoji.isEmpty || !status.text.isEmpty,
              status.expiresAt.map({ $0 > .now }) ?? true else { return nil }
        return status
    }

    public var localTimeZone: TimeZone? {
        let key = timezone?["useAutomaticTimezone"] == "false" ? "manualTimezone" : "automaticTimezone"
        guard let identifier = timezone?[key], !identifier.isEmpty else { return nil }
        return TimeZone(identifier: identifier)
    }
    public let notifyProps: [String: String]?
    private let pictureUpdatedAt: Double?
    /// Changes whenever the person uploads a new picture; zero when they never set one.
    public var pictureVersion: Int { Int(pictureUpdatedAt ?? 0) }
    public var hasProfilePicture: Bool { pictureVersion > 0 }
    public var mentionKeys: [String] {
        (notifyProps?["mention_keys"] ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    public var mentionFirstName: String? { notifyProps?["first_name"] == "true" ? firstName : nil }

    var fullName: String? {
        let name = [firstName, lastName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        return name.isEmpty ? nil : name
    }

    public var displayName: String {
        if let fullName { return fullName }
        if let nickname, !nickname.isEmpty { return nickname }
        return username
    }

    private enum CodingKeys: String, CodingKey {
        case id, username, nickname, email, position, roles, timezone, props
        case isBot = "is_bot"
        case firstName = "first_name"
        case lastName = "last_name"
        case notifyProps = "notify_props"
        case pictureUpdatedAt = "last_picture_update"
    }
}

public struct MMChannel: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let teamID: String
    public internal(set) var teamDisplayName: String?
    public internal(set) var teamSlug: String?
    public let type: String
    public let name: String
    public internal(set) var displayName: String
    public let lastPostAt: Date
    public let lastRootPostAt: Date?
    private let channelHeader: String?
    private let messageCount: Int?
    public let totalMsgCountRoot: Int?
    public var header: String { channelHeader ?? "" }
    public var totalMsgCount: Int { messageCount ?? 0 }

    private enum CodingKeys: String, CodingKey {
        case id, name, type, teamDisplayName, teamSlug
        case channelHeader = "header"
        case messageCount = "total_msg_count"
        case totalMsgCountRoot = "total_msg_count_root"
        case teamID = "team_id"
        case displayName = "display_name"
        case lastPostAt = "last_post_at"
        case lastRootPostAt = "last_root_post_at"
    }

    public func directPartnerID(for userID: String) -> String? {
        guard type == "D" else { return nil }
        let pair = name.components(separatedBy: "__")
        guard pair.count == 2, pair.contains(userID), !pair.contains("") else { return nil }
        return pair[0] == userID ? pair[1] : pair[0]
    }

    public func permalink(to postID: String, on server: URL) -> URL {
        // Teamless conversations and older cached channels use Mattermost's redirect route.
        let team = teamSlug.flatMap { $0.isEmpty ? nil : $0 } ?? "_redirect"
        return server.appending(component: team, directoryHint: .isDirectory)
            .appending(component: "pl", directoryHint: .isDirectory)
            .appending(component: postID, directoryHint: .notDirectory)
    }
}

public struct MMEmoji: Decodable, Hashable, Sendable {
    public let id: String
    public let name: String
}

public struct MMPostPage: Sendable {
    public let posts: [MMPost]
    public let hasOlder: Bool
}

public struct MMReaction: Codable, Hashable, Sendable {
    public let userID: String
    public let emojiName: String
    enum CodingKeys: String, CodingKey {
        case userID = "user_id", emojiName = "emoji_name"
    }
}

public enum MMJSONValue: Codable, Hashable, Sendable {
    case string(String), bool(Bool), number(Double), array([Self]), object([String: Self]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([Self].self) { self = .array(v) }
        else { self = .object(try c.decode([String: Self].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

public struct MMPost: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let channelID: String
    public let userID: String
    public let message: String
    public let createdAt: Date
    public internal(set) var pendingPostID: String?
    let deletedAt: Date?
    private let root: String?
    private let replies: Int?
    private let edited: Date?
    private let pinned: Bool?
    private let postType: String?
    private let attachmentIDs: [String]?
    private var metadata: Metadata?
    private let props: [String: MMJSONValue]?
    public var rootID: String { root ?? "" }
    public var isDeleted: Bool { (deletedAt?.timeIntervalSince1970 ?? 0) != 0 }
    public var replyCount: Int { replies ?? 0 }
    public var editedAt: Date? { edited.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil } }
    public var isPinned: Bool { pinned ?? false }
    public var type: String { postType ?? "" }
    public var fileIDs: [String] { attachmentIDs ?? [] }
    public var files: [MMFile] { metadata?.files ?? [] }
    public var reactions: [MMReaction] { metadata?.reactions ?? [] }
    public var properties: [String: MMJSONValue] { props ?? [:] }

    public func settingReaction(_ name: String, userID: String, added: Bool) -> MMPost {
        let reaction = MMReaction(userID: userID, emojiName: name)
        guard reactions.contains(reaction) != added else { return self }
        var copy = self
        copy.metadata = Metadata(files: metadata?.files, reactions: added ? reactions + [reaction] : reactions.filter { $0 != reaction })
        return copy
    }

    public init(pendingID: String, channelID: String, userID: String, message: String, rootID: String?, createdAt: Date) {
        self.id = pendingID
        self.pendingPostID = pendingID
        self.channelID = channelID
        self.userID = userID
        self.message = message
        self.root = rootID
        self.createdAt = createdAt
        deletedAt = nil
        replies = nil
        edited = nil
        pinned = nil
        postType = nil
        attachmentIDs = nil
        metadata = nil
        props = nil
    }

    private struct Metadata: Codable, Hashable, Sendable {
        let files: [MMFile]?
        let reactions: [MMReaction]?
    }

    private enum CodingKeys: String, CodingKey {
        case id, message, metadata, props
        case root = "root_id", replies = "reply_count", edited = "edit_at", pinned = "is_pinned"
        case postType = "type", attachmentIDs = "file_ids"
        case channelID = "channel_id"
        case userID = "user_id"
        case createdAt = "create_at"
        case pendingPostID = "pending_post_id"
        case deletedAt = "delete_at"
    }
}

public enum MattermostError: LocalizedError, Sendable {
    case invalidServer
    case invalidToken
    case invalidIdentifier
    case emptyMessage
    case invalidResponse
    case http(status: Int, message: String?)

    public var isUnauthorized: Bool {
        if case .http(status: 401, message: _) = self { return true }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .invalidServer:
            return "Mattermost requires an HTTPS server address."
        case .invalidToken:
            return "The sign-in session is missing or invalid."
        case .invalidIdentifier:
            return "Mattermost returned an invalid identifier."
        case .emptyMessage:
            return "Enter a message to send."
        case .invalidResponse:
            return "Mattermost returned an unexpected response."
        case let .http(status, message):
            return message ?? "Mattermost returned HTTP \(status)."
        }
    }
}
