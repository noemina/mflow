import MFlowCore
import SwiftUI

enum SidebarGroup: String, CaseIterable, Codable {
    case favorites = "Favorites", direct = "Direct messages", channels = "Channels"
}

enum SidebarSort: String, CaseIterable, Codable {
    case manual = "Manual", alphabetical = "Alphabetical", recent = "Recent activity"
}

struct SidebarPreferences: Codable, Equatable {
    var groups = SidebarGroup.allCases
    var sorting: [SidebarGroup: SidebarSort] = [:]
    var positions: [SidebarGroup: [String]] = [:]

    func sort(for group: SidebarGroup) -> SidebarSort {
        sorting[group] ?? (group == .favorites ? .manual : group == .direct ? .recent : .alphabetical)
    }

    func sorted(_ channels: [MMChannel], group: SidebarGroup) -> [MMChannel] {
        let order = sort(for: group)
        let rank = Dictionary(uniqueKeysWithValues: (positions[group] ?? []).enumerated().map { ($1, $0) })
        return channels.sorted { a, b in
            if order == .manual, rank[a.id] != rank[b.id] { return (rank[a.id] ?? .max) < (rank[b.id] ?? .max) }
            if order == .recent, a.lastPostAt != b.lastPostAt { return a.lastPostAt > b.lastPostAt }
            let comparison = a.workspaceTitle.localizedStandardCompare(b.workspaceTitle)
            return comparison == .orderedSame ? a.id < b.id : comparison == .orderedAscending
        }
    }

    /// Reorder just the visible slots, preserving caught-up and other teams’ rows.
    mutating func move(_ group: SidebarGroup, visible: [String], all: [String], from offsets: IndexSet, to destination: Int) {
        var moved = visible
        moved.move(fromOffsets: offsets, toOffset: destination)
        let slots = Set(visible)
        var iterator = moved.makeIterator()
        let basis = all + visible.filter { !all.contains($0) }
        let present = Set(basis)
        positions[group] = basis.map { slots.contains($0) ? iterator.next()! : $0 } +
            (positions[group] ?? []).filter { !present.contains($0) }
        sorting[group] = .manual
    }
}

struct SidebarRows {
    var favorites: [MMChannel]
    var direct: [MMChannel]
    var channels: [MMChannel]

    init(channels: [MMChannel], favorites: FavoriteDirectory, team: String?, preferences: SidebarPreferences) {
        let ids = favorites.ids(team: team)
        let scoped = channels.filter { $0.isDM || team == nil || $0.teamID == team }
        self.favorites = preferences.sorted(scoped.filter { ids.contains($0.id) }, group: .favorites)
        direct = preferences.sorted(scoped.filter { $0.isDM && !ids.contains($0.id) }, group: .direct)
        self.channels = preferences.sorted(scoped.filter { !$0.isDM && !ids.contains($0.id) }, group: .channels)
    }

    subscript(group: SidebarGroup) -> [MMChannel] {
        switch group {
        case .favorites: favorites
        case .direct: direct
        case .channels: channels
        }
    }
}

/// Reuse the sorted directory across selections. The sidebar still filters visible rows on each visit.
final class SidebarRowsCache {
    private struct Key: Equatable {
        let channels: [MMChannel]
        let favorites: FavoriteDirectory
        let team: String?
        let preferences: SidebarPreferences
        let locale: Locale
    }
    private var cached: (key: Key, rows: SidebarRows)?

    func rows(channels: [MMChannel], favorites: FavoriteDirectory, team: String?, preferences: SidebarPreferences) -> SidebarRows {
        // localizedStandardCompare uses the current locale for channel names.
        let key = Key(channels: channels, favorites: favorites, team: team, preferences: preferences, locale: .current)
        if let cached, cached.key == key { return cached.rows }
        let rows = SidebarRows(channels: channels, favorites: favorites, team: team, preferences: preferences)
        cached = (key, rows)
        return rows
    }
}
