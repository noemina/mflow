import MFlowCore
import SwiftUI

extension ChatStore {
    /// A complete catalog is only needed when the Threads screen is visible.
    func refreshThreadDirectory() async throws {
        guard let client, let user, !isOffline, !channels.isEmpty else { return }
        let previous = inbox.snapshot.threads
        var teams = Set(channels.map(\.teamID).filter { !$0.isEmpty })
        if teams.isEmpty { teams = Set(try await client.teamIDs(userID: user.id)) }

        var fetched: [String: MMFollowedThread] = [:]
        var teamIDs: [String: String] = [:]
        var completed = Set<String>()
        var denied = Set<String>()
        var error: Error?
        for team in teams.sorted() {
            try Task.checkCancellation()
            guard self.client === client else { throw CancellationError() }
            do {
                // Team lists include DMs and group messages by default. If the first team
                // fails, the next successful request still needs to include them.
                let threads = try await client.followedThreads(userID: user.id, teamID: team, excludeDirect: !completed.isEmpty)
                completed.insert(team)
                for thread in threads {
                    fetched[thread.id] = thread
                    teamIDs[thread.id] = team
                }
            } catch let failure {
                if (failure as? MattermostError)?.isUnauthorized == true { throw failure }
                if case let MattermostError.http(status, _) = failure, [403, 404].contains(status) { denied.insert(team) }
                error = failure
            }
        }
        try Task.checkCancellation()
        guard self.client === client else { throw CancellationError() }
        let covered = Set(channels.filter { channel in
            channel.teamID.isEmpty ? !completed.isEmpty : completed.contains(channel.teamID) || denied.contains(channel.teamID)
        }.map(\.id))
        fetched = fetched.filter { covered.contains($0.value.post.channelID) }
        let replace = Set(previous.values.filter { covered.contains($0.post.channelID) }.map(\.id)).union(fetched.keys)
        inbox.mergeThreadMemberships(fetched, teamIDs: teamIDs.filter { fetched[$0.key] != nil }, replacing: replace, previous: previous)
        if let error { throw error }
    }

    /// The single-thread endpoint returns 404 for both a missing membership and an unfollowed thread.
    func refreshThreadMembership(_ rootID: String, in channel: MMChannel) async throws -> String? {
        guard let client, let user, !isOffline else { return nil }
        let previous = inbox.snapshot.threads
        let team: String
        if channel.teamID.isEmpty {
            var teams = Set(channels.map(\.teamID).filter { !$0.isEmpty })
            if teams.isEmpty { teams = Set(try await client.teamIDs(userID: user.id)) }
            let cached = inbox.snapshot.threadTeams[rootID].flatMap { teams.contains($0) ? $0 : nil }
            guard let available = cached ?? teams.sorted().first else { return nil }
            team = available
        } else {
            team = channel.teamID
        }
        let thread = try await client.followedThread(rootID, teamID: team, userID: user.id)
        try Task.checkCancellation()
        guard self.client === client, channels.contains(where: { $0.id == channel.id }) else { throw CancellationError() }
        guard thread == nil || thread?.post.channelID == channel.id else { throw MattermostError.invalidResponse }
        let record = thread.map { [rootID: $0] } ?? [:]
        inbox.mergeThreadMemberships(record, teamIDs: thread == nil ? [:] : [rootID: team], replacing: [rootID], previous: previous)
        return team
    }
}

struct InboxThreadsView: View {
    let store: ChatStore
    var openThread: (MMPost) -> Void
    @State private var loading = false
    @State private var loadError: String?
    @State private var retry = 0

    private struct Request: Equatable {
        let user: String?
        let inboxUser: String
        let channels: Set<String>
        let offline: Bool
        let revision: Int
        let retry: Int
    }

    var body: some View {
        let threads = store.inbox.followedThreads
        List(threads) { thread in
            Button { openThread(thread.post) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        MessageText(source: thread.post.message.isEmpty ? "Thread" : thread.post.message).font(.headline).lineLimit(1)
                        Spacer()
                        let unread = store.inbox.snapshot.unreadReplyCount(thread)
                        if unread > 0 { UnreadBadge(.reply, count: unread) }
                    }
                    Text(thread.lastReplyAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 5).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .contextMenu {
                    if let channel = store.channel(withID: thread.post.channelID) {
                        MarkConversationReadButton(store: store, channel: channel, thread: thread)
                    }
                    OpenConversationWindowButton(route: .thread(containing: thread.post))
                }
        }
        .overlay {
            if threads.isEmpty {
                if loading { ProgressView("Loading followed threads…") }
                else if loadError == nil {
                    ContentUnavailableView(store.isOffline ? "No cached followed threads" : "No followed threads",
                                           systemImage: "bubble.left.and.bubble.right")
                }
            }
        }
        .safeAreaInset(edge: .top) {
            if let loadError {
                HStack { Text(loadError); Spacer(); Button("Retry") { retry += 1 } }.padding(8)
            } else if loading && !threads.isEmpty {
                ProgressView().controlSize(.small).padding(4)
            }
        }
        .task(id: Request(user: store.user?.id, inboxUser: store.inbox.snapshot.userID, channels: Set(store.channels.map(\.id)), offline: store.isOffline,
                          revision: store.threadFollowRevision, retry: retry)) {
            loadError = nil
            loading = !store.isOffline
            do { try await store.refreshThreadDirectory() }
            catch { if !Task.isCancelled { loadError = error.localizedDescription } }
            if !Task.isCancelled { loading = false }
        }
        .navigationTitle("Threads")
    }
}
