import MFlowCore
import SwiftUI

/// What is new in one team, counted the same way the sidebar counts it.
struct TeamActivity: Equatable {
    var mentions = 0
    var channels = 0
    var hasNews: Bool { mentions > 0 || channels > 0 }
}

extension ChatStore {
    var activityByTeam: [String: TeamActivity] {
        var result: [String: TeamActivity] = [:]
        for channel in sidebarChannels where !channel.teamID.isEmpty {
            let level = inbox.sidebarLevel(for: channel)
            guard level != .muted else { continue }
            result[channel.teamID, default: TeamActivity()].mentions += inbox.mentions(in: channel)
            if level != .quiet, inbox.unread(in: channel) > 0 || inbox.unreadThreadReplies(in: channel) > 0 {
                result[channel.teamID, default: TeamActivity()].channels += 1
            }
        }
        return result
    }
}

/// Team picker for people in many teams: type to filter, teams with news first.
struct TeamSwitcher: View {
    let store: ChatStore
    @Binding var selection: String
    let close: () -> Void
    @State private var query = ""
    @State private var hovered: String?
    @FocusState private var searching: Bool

    private var matches: [WorkspaceTeam] {
        let term = query.trimmingCharacters(in: .whitespaces)
        return store.workspaceTeams.filter { term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        let teams = matches
        let activity = store.activityByTeam
        let news = teams.filter { activity[$0.id]?.hasNews == true }
        let quiet = teams.filter { activity[$0.id]?.hasNews != true }
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find a team", text: $query).textFieldStyle(.plain).focused($searching)
                    .onSubmit { if let first = news.first ?? quiet.first { pick(first.id) } }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
            .padding(8)
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if query.isEmpty { allTeams }
                    if !news.isEmpty {
                        header("With news")
                        ForEach(news) { row($0, activity[$0.id] ?? TeamActivity()) }
                    }
                    if !quiet.isEmpty {
                        header(news.isEmpty && query.isEmpty ? "Teams" : "Caught up · \(quiet.count)")
                        ForEach(quiet) { compactRow($0) }
                    }
                    if teams.isEmpty {
                        Text(store.workspaceTeams.isEmpty ? "No teams available" : "No team matches “\(query)”")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 18)
                    }
                }.padding(.horizontal, 6).padding(.bottom, 6)
            }.frame(maxHeight: 440)
        }
        .frame(width: 300)
        .onAppear { searching = true }
    }

    private func pick(_ id: String) {
        selection = id
        close()
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func background(_ id: String) -> Color {
        selection == id ? Color.accentColor.opacity(0.14) : hovered == id ? Color.primary.opacity(0.06) : .clear
    }

    private var allTeams: some View {
        Button { pick("") } label: {
            HStack(spacing: 10) {
                Image(systemName: "square.grid.2x2").font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                Text("All Teams").fontWeight(.medium)
                Spacer()
                if selection.isEmpty { Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(Color.accentColor) }
                else { Text("⌘0").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 8).frame(height: 34)
            .background(background(""), in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 ? "" : (hovered == "" ? nil : hovered) }
    }

    private func row(_ team: WorkspaceTeam, _ activity: TeamActivity) -> some View {
        HStack(spacing: 10) {
            Button { pick(team.id) } label: {
                HStack(spacing: 10) {
                    TeamIcon(team: team, size: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: team.name).fontWeight(.semibold).lineLimit(1)
                        Group {
                            if activity.mentions > 0 { Text("^[\(activity.mentions) mention](inflect: true)") }
                            else { Text("^[\(activity.channels) channel](inflect: true) with news") }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if hovered == team.id {
                Button { close(); store.requestTeamRead(team) } label: {
                    Label("Mark Read", systemImage: "checkmark").font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered).controlSize(.small).buttonBorderShape(.capsule)
                .disabled(store.isOffline || store.markingTeamRead)
                .help("Mark everything in \(team.name) as read")
            } else if selection == team.id {
                Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(Color.accentColor)
            } else if activity.mentions > 0 {
                Text(activity.mentions.formatted()).font(.caption2.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2).background(.orange, in: Capsule())
            } else {
                Circle().fill(Color.accentColor).frame(width: 7, height: 7)
            }
        }
        .padding(.horizontal, 8).frame(height: 44)
        .background(background(team.id), in: RoundedRectangle(cornerRadius: 9))
        .onHover { hovered = $0 ? team.id : (hovered == team.id ? nil : hovered) }
    }

    private func compactRow(_ team: WorkspaceTeam) -> some View {
        Button { pick(team.id) } label: {
            HStack(spacing: 10) {
                TeamIcon(team: team, size: 22)
                Text(verbatim: team.name).lineLimit(1)
                Spacer(minLength: 0)
                if selection == team.id { Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(Color.accentColor) }
            }
            .padding(.horizontal, 9).frame(height: 30)
            .background(background(team.id), in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 ? team.id : (hovered == team.id ? nil : hovered) }
    }
}
