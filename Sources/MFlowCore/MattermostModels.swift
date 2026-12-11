import Foundation

public struct MMUser: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let username: String
    private let firstName: String?
    private let lastName: String?
    private let nickname: String?

    public var displayName: String {
        let fullName = [firstName, lastName].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: " ")
        if !fullName.isEmpty { return fullName }
        if let nickname, !nickname.isEmpty { return nickname }
        return username
    }

    private enum CodingKeys: String, CodingKey {
        case id, username, nickname
        case firstName = "first_name"
        case lastName = "last_name"
    }
}

public struct MMChannel: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let teamID: String
    public internal(set) var teamDisplayName: String?
    public let type: String
    public let name: String
    public internal(set) var displayName: String
    public let lastPostAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, name, type
        case teamID = "team_id"
        case displayName = "display_name"
        case lastPostAt = "last_post_at"
    }

    func directPartnerID(for userID: String) -> String? {
        guard type == "D" else { return nil }
        let pair = name.components(separatedBy: "__")
        guard pair.count == 2, pair.contains(userID), !pair.contains("") else { return nil }
        return pair[0] == userID ? pair[1] : pair[0]
    }
}

public struct MMPostPage: Sendable {
    public let posts: [MMPost]
    public let hasOlder: Bool
}

public struct MMPost: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let channelID: String
    public let userID: String
    public let message: String
    public let createdAt: Date
    let deletedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case id, message
        case channelID = "channel_id"
        case userID = "user_id"
        case createdAt = "create_at"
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
