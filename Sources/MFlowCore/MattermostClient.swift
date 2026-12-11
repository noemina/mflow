import Foundation

// Authenticated API endpoints return JSON directly. An HTTP redirect (including
// a redirect to an identity provider) must never forward this session's token.
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public final class MattermostClient: Sendable {
    public static let pageSize = 60

    private let api: URL
    private let token: String
    private let session: URLSession

    public convenience init(server: URL, token: String) throws {
        try self.init(server: server, token: token, configuration: .ephemeral)
    }

    init(server: URL, token: String, configuration: URLSessionConfiguration) throws {
        guard server.scheme?.lowercased() == "https", server.host?.isEmpty == false,
              server.user == nil, server.password == nil, server.query == nil, server.fragment == nil
        else { throw MattermostError.invalidServer }
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw MattermostError.invalidToken }

        self.api = server.appending(path: "api/v4", directoryHint: .isDirectory)
        self.token = token
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 25
        self.session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func currentUser() async throws -> MMUser {
        try await get(["users", "me"])
    }

    public func channels(for userID: String) async throws -> [MMChannel] {
        let channels: [MMChannel] = try await get(["users", userID, "channels"])
        let partnerIDs = channels.compactMap { $0.directPartnerID(for: userID) }
        async let fetchPartners = optionalNames { try await self.users(ids: partnerIDs) }
        async let fetchTeams = optionalNames {
            guard channels.contains(where: { !$0.teamID.isEmpty }) else { return [String: String]() }
            return try await self.teamNames(for: userID)
        }
        let (partners, teams) = try await (fetchPartners, fetchTeams)
        return channels.map { channel in
            var channel = channel
            channel.teamDisplayName = teams[channel.teamID]
            if let partnerID = channel.directPartnerID(for: userID) {
                channel.displayName = partners[partnerID]?.displayName ?? "Member \(partnerID.prefix(8))"
            } else if channel.displayName.isEmpty {
                channel.displayName = channel.name
            }
            return channel
        }.sorted {
            if $0.lastPostAt != $1.lastPostAt { return $0.lastPostAt > $1.lastPostAt }
            return $0.id < $1.id
        }
    }

    private func teamNames(for userID: String) async throws -> [String: String] {
        struct Team: Decodable {
            let id: String
            let displayName: String
            enum CodingKeys: String, CodingKey {
                case id, displayName = "display_name"
            }
        }
        let teams: [Team] = try await get(["users", userID, "teams"])
        return Dictionary(teams.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
    }

    // A directory outage should not prevent opening a channel whose membership
    // was already established. A session-expired response still requires sign-in.
    private func optionalNames<T: Sendable>(
        _ lookup: @Sendable () async throws -> [String: T]
    ) async throws -> [String: T] {
        do {
            return try await lookup()
        } catch {
            try Task.checkCancellation()
            if (error as? MattermostError)?.isUnauthorized == true { throw error }
            return [:]
        }
    }

    public func users(ids: [String]) async throws -> [String: MMUser] {
        let ids = Set(ids.filter { !$0.isEmpty }).sorted()
        var result = [String: MMUser]()
        for start in stride(from: 0, to: ids.count, by: 100) {
            let batch = Array(ids[start..<min(start + 100, ids.count)])
            let data = try await request(["users", "ids"], method: "POST", body: JSONEncoder().encode(batch))
            for user in try decode([MMUser].self, from: data) {
                result[user.id] = user
            }
        }
        return result
    }

    public func postPage(in channelID: String, before postID: String? = nil) async throws -> MMPostPage {
        struct Page: Decodable {
            let order: [String]
            let posts: [String: MMPost]
            let previousID: String?
            enum CodingKeys: String, CodingKey {
                case order, posts, previousID = "prev_post_id"
            }
        }

        var query = [
            URLQueryItem(name: "per_page", value: String(Self.pageSize)),
            URLQueryItem(name: "skipFetchThreads", value: "true")
        ]
        if let postID { query.append(URLQueryItem(name: "before", value: postID)) }
        let page: Page = try await get(["channels", channelID, "posts"], query: query)
        // The dictionary can also contain thread context that is outside this page.
        let posts = page.order.compactMap { page.posts[$0] }.filter {
            $0.channelID == channelID && ($0.deletedAt?.timeIntervalSince1970 ?? 0) == 0
        }.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }
        let hasOlder = page.previousID.map { !$0.isEmpty } ?? (page.order.count >= Self.pageSize)
        return MMPostPage(posts: posts, hasOlder: hasOlder)
    }

    public func send(_ message: String, in channelID: String, pendingPostID: String? = nil) async throws -> MMPost {
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MattermostError.emptyMessage
        }
        let fields = [
            "channel_id": channelID,
            "message": message,
            "pending_post_id": pendingPostID ?? UUID().uuidString
        ]
        let data = try await request(["posts"], method: "POST", body: JSONEncoder().encode(fields))
        return try decode(MMPost.self, from: data)
    }

    public func logout() async throws {
        _ = try await request(["users", "logout"], method: "POST")
    }

    private func get<T: Decodable>(_ path: [String], query: [URLQueryItem] = []) async throws -> T {
        let data = try await request(path, query: query)
        return try decode(T.self, from: data)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw MattermostError.invalidResponse
        }
    }

    private func request(
        _ path: [String], query: [URLQueryItem] = [], method: String = "GET", body: Data? = nil
    ) async throws -> Data {
        var url = api
        for part in path {
            guard !part.isEmpty, part.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }) else { throw MattermostError.invalidIdentifier }
            url.append(component: part, directoryHint: .notDirectory)
        }
        if !query.isEmpty { url.append(queryItems: query) }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MattermostError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            struct ErrorResponse: Decodable { let message: String }
            let error = try? JSONDecoder().decode(ErrorResponse.self, from: data)
            throw MattermostError.http(status: http.statusCode, message: error?.message)
        }
        return data
    }
}
