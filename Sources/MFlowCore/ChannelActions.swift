import Foundation

private struct ChannelPostList: Decodable {
    let order: [String]
    let posts: [String: MMPost]

    var ordered: [MMPost] {
        order.compactMap { posts[$0] }.filter { ($0.deletedAt?.timeIntervalSince1970 ?? 0) == 0 }
    }
}

extension MattermostClient {
    /// The server's current image for a person, including externally managed pictures.
    public func profileImage(userID: String) async throws -> Data {
        try await image(["users", userID, "image"])
    }

    /// The team's icon, or nil when the team has none.
    public func teamIcon(teamID: String) async throws -> Data? {
        do { return try await image(["teams", teamID, "image"]) }
        catch let error as MattermostError {
            if case .http(status: 404, message: _) = error { return nil }
            throw error
        }
    }

    public func customEmoji() async throws -> [MMEmoji] {
        var catalog: [MMEmoji] = []
        var page = 0
        while true {
            let next: [MMEmoji] = try await get(["emoji"], query: [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "per_page", value: "200"),
                URLQueryItem(name: "sort", value: "name")
            ])
            catalog.append(contentsOf: next)
            if next.count < 200 { return catalog }
            page += 1
        }
    }

    public func emojiImage(id: String) async throws -> Data {
        try await image(["emoji", id, "image"])
    }

    private func image(_ path: [String]) async throws -> Data {
        var request = try authenticatedRequest(path)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        try validate(response, data: data)
        return data
    }

    public func singlePost(_ postID: String) async throws -> MMPost {
        try await get(["posts", postID])
    }

    public func context(around postID: String, in channelID: String) async throws -> [MMPost] {
        let anchor = try await singlePost(postID)
        guard anchor.channelID == channelID else { throw MattermostError.invalidResponse }
        let route = ["channels", channelID, "posts"]
        let common = [URLQueryItem(name: "per_page", value: "30"), URLQueryItem(name: "skipFetchThreads", value: "true")]
        async let older: ChannelPostList = get(route, query: common + [.init(name: "before", value: postID)])
        async let newer: ChannelPostList = get(route, query: common + [.init(name: "after", value: postID)])
        let (before, after) = try await (older, newer)
        let posts = (before.ordered + [anchor] + after.ordered).filter { $0.channelID == channelID }
        return Dictionary(posts.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest }).values.sorted {
            ($0.createdAt, $0.id) < ($1.createdAt, $1.id)
        }
    }

    public func timeline(after postID: String, in channelID: String, collapsed: Bool = true) async throws -> [MMPost] {
        let page: ChannelPostList = try await get(["channels", channelID, "posts"], query: [
            .init(name: "after", value: postID), .init(name: "per_page", value: String(Self.pageSize)),
            .init(name: "collapsedThreads", value: String(collapsed)), .init(name: "skipFetchThreads", value: "true")
        ])
        return page.ordered.filter { $0.channelID == channelID }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    public func searchMessages(_ terms: String, teamID: String? = nil, page: Int = 0) async throws -> [MMPost] {
        struct Search: Encodable {
            let terms: String
            let page: Int
            let per_page = 50
            let is_or_search = false
        }
        let route = teamID.map { ["teams", $0, "posts", "search"] } ?? ["posts", "search"]
        let data = try await request(route, method: "POST", body: JSONEncoder().encode(Search(terms: terms, page: page)))
        return try decode(ChannelPostList.self, from: data).ordered
    }

    public func savedMessages(userID: String, page: Int = 0) async throws -> [MMPost] {
        let list: ChannelPostList = try await get(["users", userID, "posts", "flagged"], query: [
            .init(name: "page", value: String(page)), .init(name: "per_page", value: String(Self.pageSize))
        ])
        return list.ordered
    }

    public func savedPostIDs(userID: String) async throws -> Set<String> {
        struct Preference: Decodable { let category, name, value: String }
        let preferences: [Preference] = try await get(["users", userID, "preferences"])
        return Set(preferences.lazy.filter { $0.category == "flagged_post" && $0.value == "true" }.map(\.name))
    }

    public func setSaved(_ saved: Bool, postID: String, userID: String) async throws {
        let preference = ["user_id": userID, "category": "flagged_post", "name": postID, "value": "true"]
        let route = ["users", userID, "preferences"] + (saved ? [] : ["delete"])
        _ = try await request(route, method: saved ? "PUT" : "POST", body: JSONEncoder().encode([preference]))
    }

    public func channelTimeZones(in channelID: String) async throws -> [String] {
        try await get(["channels", channelID, "timezones"])
    }

    public func memberCount(in channelID: String) async throws -> Int {
        struct Stats: Decodable { let member_count: Int }
        let stats: Stats = try await get(["channels", channelID, "stats"])
        return stats.member_count
    }

    public func pinnedMessages(channelID: String) async throws -> [MMPost] {
        let list: ChannelPostList = try await get(["channels", channelID, "pinned"])
        return list.ordered
    }

    public func setPinned(_ pinned: Bool, postID: String) async throws {
        _ = try await request(["posts", postID, pinned ? "pin" : "unpin"], method: "POST")
    }

    @discardableResult public func editMessage(_ message: String, postID: String) async throws -> MMPost {
        let data = try await request(["posts", postID, "patch"], method: "PUT", body: JSONEncoder().encode(["message": message]))
        return try decode(MMPost.self, from: data)
    }

    public func deleteMessage(_ postID: String) async throws {
        _ = try await request(["posts", postID], method: "DELETE")
    }

    public func react(_ emoji: String, add: Bool, postID: String, userID: String) async throws {
        if add {
            let values = ["emoji_name": emoji, "user_id": userID, "post_id": postID]
            _ = try await request(["reactions"], method: "POST", body: JSONEncoder().encode(values))
        } else {
            _ = try await request(["users", userID, "posts", postID, "reactions", emoji], method: "DELETE")
        }
    }

    public func searchPeople(_ term: String, channelID: String? = nil) async throws -> [MMUser] {
        struct Query: Encodable {
            let term: String
            let in_channel_id: String?
            let limit = 12
        }
        let data = try await request(["users", "search"], method: "POST",
                                     body: JSONEncoder().encode(Query(term: term, in_channel_id: channelID)))
        return try decode([MMUser].self, from: data)
    }

    func users(usernames: [String]) async throws -> [MMUser] {
        let data = try await request(["users", "usernames"], method: "POST", body: JSONEncoder().encode(usernames))
        return try decode([MMUser].self, from: data)
    }

    public func user(named username: String) async throws -> MMUser? {
        try await users(usernames: [username]).first { $0.username.caseInsensitiveCompare(username) == .orderedSame }
    }

    public func openDirectMessage(with otherUserID: String, userID: String) async throws -> MMChannel {
        try await openDirectMessage(with: [otherUserID], userID: userID)
    }

    public func openDirectMessage(with recipients: [String], userID: String) async throws -> MMChannel {
        guard (1...7).contains(recipients.count), Set(recipients).count == recipients.count,
              recipients.count == 1 || !recipients.contains(userID) else { throw MattermostError.invalidIdentifier }
        let endpoint = recipients.count == 1 ? "direct" : "group"
        let data = try await request(["channels", endpoint], method: "POST",
                                     body: JSONEncoder().encode([userID] + recipients))
        return try decode(MMChannel.self, from: data)
    }

    public func createChannel(teamID: String, displayName: String, name: String, isPrivate: Bool) async throws -> MMChannel {
        let fields = ["team_id": teamID, "display_name": displayName, "name": name, "type": isPrivate ? "P" : "O"]
        let data = try await request(["channels"], method: "POST", body: JSONEncoder().encode(fields))
        return try decode(MMChannel.self, from: data)
    }
}
