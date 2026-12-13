import Foundation
import MFlowCore

enum InboxRule: String, Codable, CaseIterable, Sendable {
    case automatic, all, mentions, directMentions, off

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .all: "All messages"
        case .mentions: "Mentions and threads"
        case .directMentions: "Direct mentions only"
        case .off: "Off"
        }
    }

    func resolved(favorite: Bool, direct: Bool) -> Self {
        if direct { return .all }
        if self != .automatic { return self }
        return favorite ? .all : .mentions
    }

    var includesThreads: Bool { self == .all || self == .mentions }
}

enum DesktopAlerts: String, CaseIterable, Sendable {
    case inherited = "default", all, mention, none
    var title: String {
        switch self {
        case .inherited: "Use account setting"
        case .all: "All messages"
        case .mention: "Mentions"
        case .none: "None"
        }
    }

    init(props: [String: String]) {
        self = Self(rawValue: props["desktop"] ?? "") ?? .inherited
    }

    func allows(direct: Bool, mentioned: Bool, followedReply: Bool, global: String?) -> Bool {
        let effective = self == .inherited ? Self(rawValue: global ?? "") ?? .mention : self
        switch effective {
        case .none: return false
        case .all: return true
        case .mention, .inherited: return direct || mentioned || followedReply
        }
    }
}

struct FavoriteDirectory: Codable, Equatable, Sendable {
    var byTeam: [String: Set<String>] = [:]
    var names: [String: String] = [:]

    func ids(team: String?) -> Set<String> {
        if let team { return byTeam[team] ?? [] }
        return byTeam.values.reduce(into: Set<String>()) { $0.formUnion($1) }
    }

    func teams(for id: String) -> [String] {
        byTeam.keys.filter { byTeam[$0]?.contains(id) == true }.sorted()
    }

    // A failed team fetch must not remove its cached stars.
    func refreshed(client: MattermostClient, userID: String, knownTeams: Set<String>) async -> (Self, Bool) {
        var updated = self
        var partial = false
        if let names = try? await client.favoriteTeamNames(userID: userID) {
            updated.names = names
        } else { partial = true }
        let teams = knownTeams.union(updated.names.keys)
        updated.byTeam = byTeam.filter { teams.contains($0.key) }
        await withTaskGroup(of: (String, Set<String>?).self) { group in
            var iterator = teams.makeIterator()
            func submit(_ team: String) {
                group.addTask { (team, try? await client.favorites(userID: userID, teamID: team)) }
            }
            for _ in 0..<min(4, teams.count) { if let team = iterator.next() { submit(team) } }
            for await (team, ids) in group {
                if let ids { updated.byTeam[team] = ids } else { partial = true }
                if let next = iterator.next() { submit(next) }
            }
        }
        return (updated, partial)
    }
}

extension InboxStore {
    var favorites: FavoriteDirectory { snapshot.favorites ?? FavoriteDirectory() }

    func rule(for channel: MMChannel) -> InboxRule {
        settings.rules?[channel.id] ?? .automatic
    }

    func effectiveRule(for channel: MMChannel) -> InboxRule {
        rule(for: channel).resolved(favorite: favorites.byTeam[channel.teamID]?.contains(channel.id) == true, direct: channel.isDM)
    }

    func shouldNotify(_ post: MMPost, in channel: MMChannel, user: MMUser) -> Bool {
        guard !post.isDeleted, !post.isMembershipNotice, post.userID != user.id,
              let member = memberships[channel.id] else { return false }
        let thread = snapshot.threads[post.rootID]
        let key = thread == nil ? channel.id : "thread-" + post.rootID
        guard post.createdAt > (thread?.lastViewedAt ?? member.lastViewedAt),
              (snapshot.snoozed[key] ?? .distantPast) <= .now else { return false }
        let match = InboxMentionMatcher(user: user, keywords: keywords, directOnly: false,
                                        broadcast: member.notifyProps["ignore_channel_mentions"] != "on")
        let alerts = DesktopAlerts(props: member.notifyProps)
        if alerts == .inherited && member.notifyProps["mark_unread"] == "mention" { return false }
        let localThreads = member.notifyProps["desktop_threads"]
        let threadAlerts = localThreads == nil || localThreads == "default" ? user.notifyProps?["desktop_threads"] : localThreads
        return alerts.allows(direct: channel.isDM, mentioned: match.matches(post.message),
            followedReply: thread != nil && (threadAlerts ?? "all") == "all", global: user.notifyProps?["desktop"])
    }

    // Sidebar visibility follows Mattermost's unread preference separately from
    // whether a message deserves a card or an interruption.
    func sidebarLevel(for channel: MMChannel) -> FollowLevel {
        if memberships[channel.id]?.notifyProps["mark_unread"] == "mention" { return .quiet }
        return effectiveRule(for: channel) == .all ? .everything : .mentions
    }
}

enum InboxReason: Hashable, Codable, Sendable {
    case favorite, direct, thread, override(InboxRule), mention, broadcast(String), keyword(String)

    var explanation: String {
        switch self {
        case .favorite: "Favorites include all messages automatically."
        case .direct: "Direct and group messages always appear in your Inbox."
        case .thread: "You follow this thread."
        case .override(let rule): "You chose “\(rule.title)” for this channel."
        case .mention: "You were mentioned directly."
        case .broadcast(let name): "A message mentions \(name)."
        case .keyword(let word): "A message matches “\(word)”."
        }
    }
}

extension InboxItem {
    var explanations: [InboxReason] {
        if kind == .thread { return [.thread] }
        if kind == .direct { return [.direct] }
        if let reasons, !reasons.isEmpty { return reasons }
        return kind == .following ? [.override(.all)] : [.mention]
    }
}
