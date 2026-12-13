import Foundation

/// Mattermost stores a conversation in one sidebar category per team. Keep the
/// original JSON so a move also preserves fields added by newer servers.
public struct MMFavoriteMove: Sendable {
    public let teamID: String
    public let previousCustomCategory: String?
    public let changesMuteTo: Bool?
    fileprivate let body: Data
    fileprivate let userID: String
    fileprivate let channelID: String
    fileprivate let adding: Bool
}

extension MattermostClient {
    private func categoriesPath(_ user: String, _ team: String) -> [String] {
        ["users", user, "teams", team, "channels", "categories"]
    }

    private struct CategoryList: Decodable {
        struct Category: Decodable {
            let type: String
            let channel_ids: [String]?
        }
        let categories: [Category]
    }

    public func favorites(userID: String, teamID: String) async throws -> Set<String> {
        let list: CategoryList = try await get(categoriesPath(userID, teamID))
        guard let favorites = list.categories.first(where: { $0.type == "favorites" }) else {
            throw MattermostError.invalidResponse
        }
        return Set(favorites.channel_ids ?? [])
    }

    /// Re-read before every edit. Never reconstruct a category from visible rows.
    public func favoriteMove(userID: String, teamID: String, channel: MMChannel, adding: Bool) async throws -> MMFavoriteMove? {
        let direct = ["D", "G"].contains(channel.type)
        guard !teamID.isEmpty, direct || teamID == channel.teamID else { throw MattermostError.invalidResponse }
        let data = try await request(categoriesPath(userID, teamID))
        guard let list = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let categories = list["categories"] as? [[String: Any]],
              categories.allSatisfy({ $0["team_id"] as? String == teamID && $0["user_id"] as? String == userID &&
                  ($0["channel_ids"] is [String] || $0["channel_ids"] is NSNull) }) else {
            throw MattermostError.invalidResponse
        }
        let destination = adding ? "favorites" : (direct ? "direct_messages" : "channels")
        guard var target = categories.first(where: { $0["type"] as? String == destination }) else {
            throw MattermostError.invalidResponse
        }
        var ids = target["channel_ids"] as? [String] ?? []
        let source = categories.first { ($0["channel_ids"] as? [String])?.contains(channel.id) == true }
        // A concurrent unfavorite may have placed the channel in a new custom category.
        guard !ids.contains(channel.id), adding || source?["type"] as? String == "favorites" else { return nil }
        ids.insert(channel.id, at: 0)
        target["channel_ids"] = ids
        var changes = [target]
        if var source {
            source["channel_ids"] = (source["channel_ids"] as? [String] ?? []).filter { $0 != channel.id }
            changes.append(source)
        }
        let muted = target["muted"] as? Bool ?? false
        return MMFavoriteMove(teamID: teamID,
            previousCustomCategory: source?["type"] as? String == "custom" ? source?["display_name"] as? String : nil,
            changesMuteTo: (source?["muted"] as? Bool ?? false) == muted ? nil : muted,
            body: try JSONSerialization.data(withJSONObject: changes), userID: userID, channelID: channel.id, adding: adding)
    }

    @discardableResult
    public func applyFavoriteMove(_ move: MMFavoriteMove) async throws -> Set<String> {
        let data = try await request(categoriesPath(move.userID, move.teamID), method: "PUT", body: move.body)
        let changed = try decode([CategoryList.Category].self, from: data)
        guard let favorites = changed.first(where: { $0.type == "favorites" }),
              (favorites.channel_ids ?? []).contains(move.channelID) == move.adding else {
            throw MattermostError.invalidResponse
        }
        return Set(favorites.channel_ids ?? [])
    }
}
