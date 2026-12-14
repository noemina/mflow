import MFlowCore
import SwiftUI

private enum ShelfScope {
    case all, direct, channels

    func includes(_ channel: MMChannel?) -> Bool {
        switch self {
        case .all: true
        case .direct: channel?.isDM == true
        case .channels: channel?.isDM == false
        }
    }
}

private struct ShelfFilters: View {
    @Binding var scope: ShelfScope
    let total: Int
    let direct: Int
    let channels: Int

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                WorkspaceFilterPill(title: String(localized: "All"), count: total, selected: scope == .all) { scope = .all }
                WorkspaceFilterPill(title: String(localized: "Direct"), count: direct, selected: scope == .direct) { scope = .direct }
                WorkspaceFilterPill(title: String(localized: "Channels"), count: channels, selected: scope == .channels) { scope = .channels }
            }
        }.scrollIndicators(.hidden)
    }
}

private struct ShelfCard: ViewModifier {
    @State private var hovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        content
            .background(.quaternary.opacity(hovered ? 0.6 : 0.35), in: shape)
            .overlay { shape.strokeBorder(.quaternary) }
            .contentShape(shape)
            .onTranscriptHover { hovered = $0 }
    }
}

struct DraftsShelf: View {
    let store: ChatStore
    var embedded = false
    let open: (JumpRoute) -> Void
    @State private var scope = ShelfScope.all
    @State private var query = ""

    var body: some View {
        let queued = store.queuedMessages.map { DraftPreview(store: store, queued: $0) }
        let drafts = store.draftChannelIDs.map { DraftPreview(store: store, key: $0) }
        let all = queued + drafts
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(spacing: 0) {
            if let error = store.draftSyncError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary).padding(10)
            }
            if all.isEmpty {
                ContentUnavailableView("No drafts", systemImage: "square.and.pencil", description: Text("Unsent messages will appear here."))
            } else {
                messages(queued: queued.filter { $0.matches(scope, text) }, drafts: drafts.filter { $0.matches(scope, text) })
                    .safeAreaBar(edge: .top, spacing: 0) {
                        ShelfFilters(scope: $scope, total: all.count,
                                     direct: all.count { $0.channel?.isDM == true },
                                     channels: all.count { $0.channel?.isDM == false })
                            .padding(.horizontal, 16).padding(.vertical, 8)
                    }
            }
        }
        .navigationTitle("Drafts")
        .navigationSubtitle(all.isEmpty ? Text("All Teams") : Text("^[\(all.count) message](inflect: true) · All Teams"))
        .workspaceFilter("Filter drafts and outbox", id: "drafts.filter", text: $query, embedded: embedded)
    }

    private func messages(queued: [DraftPreview], drafts: [DraftPreview]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                section("Outbox", queued)
                section("Unsent drafts", drafts)
            }.padding(.horizontal, 14).padding(.bottom, 12)
        }
        .overlay {
            if queued.isEmpty && drafts.isEmpty {
                ContentUnavailableView("No matching messages", systemImage: "line.3.horizontal.decrease")
            }
        }
        .transcriptHoverViewport()
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, _ items: [DraftPreview]) -> some View {
        if !items.isEmpty {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.top, 10).accessibilityAddTraits(.isHeader)
            ForEach(items) { item in
                DraftMessageRow(store: store, item: item, open: open)
            }
        }
    }
}

private struct DraftPreview: Identifiable {
    let id: String
    let channel: MMChannel?
    let route: JumpRoute
    let text: String
    let files: [String]
    let remoteCount: Int
    let queued: QueuedMessage?

    @MainActor init(store: ChatStore, key: String) {
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        let channelID = parts.first ?? key
        id = key
        channel = store.channel(withID: channelID)
        route = parts.count == 2 ? .thread(channelID: channelID, rootID: parts[1]) : .channel(channelID)
        text = store.draftText(in: key)
        files = store.attachments.staged(for: key).map(\.name)
        remoteCount = store.draftFileIDs(in: key).count
        queued = nil
    }

    @MainActor init(store: ChatStore, queued: QueuedMessage) {
        id = queued.id
        channel = store.channel(withID: queued.channelID)
        route = queued.rootID.map { .thread(channelID: queued.channelID, rootID: $0) } ?? .channel(queued.channelID)
        text = queued.text
        files = queued.files.map(\.name)
        remoteCount = queued.remoteFileIDs.count
        self.queued = queued
    }

    func matches(_ scope: ShelfScope, _ query: String) -> Bool {
        guard scope.includes(channel) else { return false }
        return query.isEmpty || text.localizedCaseInsensitiveContains(query)
            || channel?.workspaceTitle.localizedCaseInsensitiveContains(query) == true
            || channel?.teamDisplayName?.localizedCaseInsensitiveContains(query) == true
            || files.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

private struct DraftMessageRow: View {
    let store: ChatStore
    let item: DraftPreview
    let open: (JumpRoute) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let queued = item.queued {
                preview
                outboxActions(queued)
            } else {
                Button { open(item.route) } label: { preview }
                    .buttonStyle(.plain).accessibilityHint("Continue editing this draft")
                    .contextMenu {
                        Button("Continue Editing") { open(item.route) }
                        OpenConversationWindowButton(route: item.route)
                    }
                if let conflict = store.draftConflicts[item.id] { resolution(conflict) }
            }
        }
        .modifier(ShelfCard())
        .environment(\.messageTeamID, item.channel?.teamID ?? "")
    }

    private var preview: some View {
        HStack(alignment: .top, spacing: 10) {
            if let channel = item.channel, channel.isDM {
                WorkspaceAvatar(name: channel.workspaceTitle, id: channel.id, size: 36,
                                user: store.user.flatMap { channel.directPartnerID(for: $0.id) })
            } else {
                Image(systemName: item.channel?.channelSymbol ?? "bubble.left")
                    .font(.title3.weight(.medium)).foregroundStyle(Color.accentColor)
                    .frame(width: 36, height: 36).background(Color.accentColor.opacity(0.12), in: Circle())
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if let channel = item.channel {
                        Text(verbatim: channel.workspaceTitle).fontWeight(.semibold).lineLimit(1)
                        ChannelTeamTag(store: store, channel: channel, alwaysShowTeam: true).layoutPriority(-1)
                    } else { Text("Conversation").fontWeight(.semibold) }
                    Spacer(minLength: 0)
                    if item.queued == nil {
                        Image(systemName: "square.and.pencil").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    }
                }
                if !item.text.isEmpty {
                    MessageText(source: item.text).lineLimit(3).multilineTextAlignment(.leading)
                }
                if case .thread = item.route {
                    Label("Thread reply", systemImage: UnreadBadge.Kind.reply.symbol).font(.caption).foregroundStyle(.secondary)
                }
                Group {
                    if !item.files.isEmpty {
                        Label(item.files.joined(separator: ", "), systemImage: "paperclip").lineLimit(1).truncationMode(.middle)
                    }
                    if item.remoteCount > 0 {
                        Label("\(item.remoteCount) attached from Mattermost", systemImage: "paperclip")
                    }
                }
                .font(item.text.isEmpty ? .body : .caption)
                .foregroundStyle(item.text.isEmpty ? .primary : .secondary)
            }
            .labelStyle(.titleAndIcon)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private func outboxActions(_ queued: QueuedMessage) -> some View {
        HStack {
            if let failure = queued.failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                Label("Waiting to send", systemImage: "clock").foregroundStyle(.secondary)
            }
            Spacer()
            if queued.failure != nil { Button("Retry") { Task { await store.retryQueued(queued.id) } } }
            Button("Discard", role: .destructive) { store.discardQueued(queued.id) }
        }.font(.caption).controlSize(.small).padding(.horizontal, 14).padding(.bottom, 12)
    }

    private func resolution(_ conflict: DraftConflict) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Label(conflict.remote == nil ? "This draft was deleted on Mattermost." : "This draft also changed on Mattermost.",
                  systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            if let remote = conflict.remote {
                Text(verbatim: remote.message).foregroundStyle(.secondary).lineLimit(3)
            }
            HStack {
                Button("Keep Mac version") { store.resolveDraftConflict(in: item.id, keepLocal: true) }
                Button("Use Mattermost version") { store.resolveDraftConflict(in: item.id, keepLocal: false) }
            }
        }.font(.caption).controlSize(.small).padding(.horizontal, 14).padding(.bottom, 12)
    }
}

struct SavedShelf: View {
    let store: ChatStore
    var embedded = false
    let open: (MMPost) -> Void
    @State private var posts: [MMPost] = []
    @State private var reload = 0
    @State private var loading = true
    @State private var errorText: String?
    @State private var scope = ShelfScope.all
    @State private var query = ""

    private func matches(_ post: MMPost, text: String) -> Bool {
        let channel = store.channel(withID: post.channelID)
        guard scope.includes(channel) else { return false }
        if text.isEmpty { return true }
        let author = store.users[post.userID] ?? store.inbox.authors[post.userID]
        return post.message.localizedCaseInsensitiveContains(text)
            || author?.displayName.localizedCaseInsensitiveContains(text) == true
            || author?.username.localizedCaseInsensitiveContains(text) == true
            || channel?.workspaceTitle.localizedCaseInsensitiveContains(text) == true
            || channel?.teamDisplayName?.localizedCaseInsensitiveContains(text) == true
            || post.files.contains { $0.name.localizedCaseInsensitiveContains(text) }
    }

    var body: some View {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = posts.filter { matches($0, text: text) }
        VStack(spacing: 0) {
            if posts.isEmpty && loading {
                ProgressView("Loading saved messages…")
            } else if let errorText, posts.isEmpty {
                ContentUnavailableView {
                    Label("Couldn’t load saved messages", systemImage: "bookmark")
                } description: { Text(errorText) } actions: { Button("Retry") { reload += 1 } }
            } else if posts.isEmpty {
                ContentUnavailableView("No saved messages", systemImage: "bookmark",
                                       description: Text("Choose Save Message from a message’s menu."))
            } else {
                if let errorText {
                    HStack {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(errorText).lineLimit(2)
                        Spacer()
                        Button("Retry") { reload += 1 }
                    }.font(.callout).padding(.horizontal, 16).padding(.vertical, 6)
                }
                messages(visible)
            }
        }
        .navigationTitle("Saved")
        .navigationSubtitle(posts.isEmpty ? Text("All Teams") : Text("^[\(posts.count) message](inflect: true) · All Teams"))
        .workspaceFilter("Filter saved messages", id: "saved.filter", text: $query, embedded: embedded)
        .task(id: reload) { await load() }
    }

    private var filters: some View {
        let direct = posts.count { store.channel(withID: $0.channelID)?.isDM == true }
        let channels = posts.count { store.channel(withID: $0.channelID)?.isDM == false }
        return HStack {
            ShelfFilters(scope: $scope, total: posts.count, direct: direct, channels: channels)
            if loading { ProgressView("Loading more saved messages…").labelsHidden().controlSize(.small) }
        }.padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func messages(_ visible: [MMPost]) -> some View {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: .now)
        let week = calendar.date(byAdding: .day, value: -7, to: start) ?? .distantPast
        let groups = Dictionary(grouping: visible) { post in
            post.createdAt >= start ? 0 : post.createdAt >= week ? 1 : 2
        }
        let headings: [LocalizedStringKey] = ["Today", "This week", "Earlier"]
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(headings.indices, id: \.self) { index in
                    if let group = groups[index] {
                        Text(headings[index]).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.top, 10).accessibilityAddTraits(.isHeader)
                        ForEach(group) { post in
                            SavedMessageRow(store: store, post: post, open: { open(post) },
                                            remove: { Task { await remove(post) } })
                        }
                    }
                }
            }.padding(.horizontal, 14).padding(.bottom, 12)
        }
        .overlay {
            if visible.isEmpty && !loading {
                ContentUnavailableView("No matching messages", systemImage: "line.3.horizontal.decrease")
            }
        }
        .safeAreaBar(edge: .top, spacing: 0) { filters }
        .transcriptHoverViewport()
    }

    private func load() async {
        guard let client = store.client, let me = store.user else { return }
        loading = true
        errorText = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            // Mattermost can filter inaccessible posts after paging. The preference
            // count tells us when a short page may still have older saves behind it.
            async let savedCount = try? client.savedPostIDs(userID: me.id).count
            var seen = Set<String>()
            var page = 0
            while true {
                try Task.checkCancellation()
                let received = try await client.savedMessages(userID: me.id, page: page)
                guard !Task.isCancelled, store.client === client else { return }
                let fresh = received.filter { seen.insert($0.id).inserted }
                if page == 0 { posts = fresh } else { posts.append(contentsOf: fresh) }
                await store.resolveAuthors(fresh)
                page += 1
                if received.count < MattermostClient.pageSize || fresh.isEmpty {
                    guard page * MattermostClient.pageSize < (await savedCount ?? 0) else { break }
                }
            }
        } catch {
            if !Task.isCancelled, store.client === client { errorText = error.localizedDescription }
        }
    }

    private func remove(_ post: MMPost) async {
        guard let me = store.user, let client = store.client else { return }
        do {
            try await client.setSaved(false, postID: post.id, userID: me.id)
            guard store.client === client else { return }
            posts.removeAll { $0.id == post.id }
            // Removing a row shifts the server offsets for any outstanding pages.
            if loading { reload += 1 }
        } catch {
            if store.client === client { store.showError(error) }
        }
    }
}

private struct SavedMessageRow: View {
    let store: ChatStore
    let post: MMPost
    let open: () -> Void
    let remove: () -> Void

    private var name: String {
        store.users[post.userID]?.displayName ?? store.inbox.authors[post.userID]?.displayName ?? String(localized: "Member")
    }

    var body: some View {
        let channel = store.channel(withID: post.channelID)
        HStack(alignment: .top, spacing: 0) {
            Button(action: open) {
                HStack(alignment: .top, spacing: 10) {
                    WorkspaceAvatar(name: name, id: post.userID, size: 36, user: post.userID)
                    VStack(alignment: .leading, spacing: 5) {
                        header(channel)
                        if !post.message.isEmpty {
                            MessageText(source: post.message).lineLimit(3).multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !post.rootID.isEmpty || !post.files.isEmpty || !post.fileIDs.isEmpty {
                            details
                        }
                    }
                }
                .padding(.leading, 14).padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityHint("Opens this message in context")
            Button("Remove from Saved", systemImage: "bookmark.fill", action: remove)
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(Color.accentColor)
                .help("Remove from Saved").padding(.horizontal, 12).padding(.top, 12)
        }
        .modifier(ShelfCard())
        .environment(\.messageTeamID, channel?.teamID ?? "")
        .contextMenu {
            Button("Open Message in Context", action: open)
            OpenConversationWindowButton(route: .message(channelID: post.channelID, postID: post.id))
            Divider()
            Button("Remove from Saved", systemImage: "bookmark.slash", action: remove)
        }
    }

    private func header(_ channel: MMChannel?) -> some View {
        let fromMe = post.userID == store.user?.id
        let author = Text(verbatim: fromMe ? String(localized: "You") : name)
            .fontWeight(.semibold).authorLink(post.userID).lineLimit(1)
        let source = HStack(spacing: 6) {
            if let channel {
                MessageChannelTag(channel: channel, fromMe: fromMe)
                ChannelTeamTag(store: store, channel: channel, alwaysShowTeam: true).layoutPriority(-1)
            }
        }
        let time = Text(post.createdAt, format: .relative(presentation: .named))
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            .help(post.createdAt.formatted(date: .abbreviated, time: .shortened))
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 6) { author; source; Spacer(minLength: 6); time }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) { author; Spacer(minLength: 4); time }
                source
            }
        }
    }

    private var details: some View {
        HStack(spacing: 10) {
            if !post.rootID.isEmpty {
                Label("Thread reply", systemImage: UnreadBadge.Kind.reply.symbol)
            }
            if !post.files.isEmpty {
                Label(post.files.map(\.name).joined(separator: ", "), systemImage: "paperclip")
                    .truncationMode(.middle)
            } else if !post.fileIDs.isEmpty {
                Label("^[\(post.fileIDs.count) attachment](inflect: true)", systemImage: "paperclip")
            }
        }
        .labelStyle(.titleAndIcon).lineLimit(1)
        .font(post.message.isEmpty ? .body : .caption)
        .foregroundStyle(post.message.isEmpty ? .primary : .secondary)
    }
}

private struct ConversationCreation<Content: View>: View {
    let store: ChatStore
    let title: String
    let action: String
    let valid: Bool
    let create: (MattermostClient, MMUser) async throws -> MMChannel
    let open: (MMChannel) -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var created: MMChannel?
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.bold())
            content().disabled(busy || created != nil)
            if let errorText { Text(errorText).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button(created == nil ? action : "Retry Refresh") {
                    busy = true
                    Task { await submit() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || (!valid && created == nil) || store.client == nil || store.user == nil)
            }
        }.padding(18).frame(width: 450).interactiveDismissDisabled(busy)
    }

    private func submit() async {
        defer { busy = false }
        errorText = nil
        guard let client = store.client, let user = store.user else { return }
        do {
            // A failed directory refresh must never repeat a successful channel creation.
            if created == nil { created = try await create(client, user) }
            guard store.client === client, let created else { dismiss(); return }
            await store.reloadChannels()
            guard store.client === client else { dismiss(); return }
            guard let channel = store.channel(withID: created.id) else {
                errorText = "The conversation exists, but the sidebar hasn’t refreshed yet. Try refreshing again."
                return
            }
            open(channel)
            dismiss()
        } catch { errorText = error.localizedDescription }
    }
}

struct NewChannel: View {
    let store: ChatStore
    let currentTeam: String
    let open: (MMChannel) -> Void
    @State private var teamID = ""
    @State private var displayName = ""
    @State private var customName: String?
    @State private var isPrivate = false

    private var title: String { displayName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var name: String {
        customName ?? String(title.folding(options: .diacriticInsensitive, locale: nil).lowercased()
            .split { !$0.isASCII || !($0.isLetter || $0.isNumber) }.joined(separator: "-").prefix(64))
    }
    private var validName: Bool {
        name.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,62}[a-z0-9]/) != nil && !name.contains("__")
    }

    var body: some View {
        let teams = store.workspaceTeams
        ConversationCreation(store: store, title: "New channel", action: "Create Channel",
                             valid: teams.contains { $0.id == teamID } && (1...64).contains(title.count) && validName,
                             create: { client, _ in
            try await client.createChannel(teamID: teamID, displayName: title, name: name, isPrivate: isPrivate)
        }, open: open) {
            if teams.isEmpty {
                Text("No teams available. Refresh your workspace and try again.")
            } else {
                Picker("Team", selection: $teamID) {
                    Text("Choose a team").tag("")
                    ForEach(teams) { Text(verbatim: $0.name).tag($0.id) }
                }
            }
            TextField("Channel name", text: $displayName).textFieldStyle(.roundedBorder)
            if title.count > 64 { Text("Use at most 64 characters.").foregroundStyle(.red) }
            HStack {
                Text("/channels/").foregroundStyle(.secondary)
                TextField("Channel URL", text: Binding(get: { name }, set: { customName = $0 }))
                    .textFieldStyle(.roundedBorder)
                if customName != nil { Button("Reset") { customName = nil } }
            }
            if !validName && (!title.isEmpty || customName != nil) {
                Text("Use 2–64 lowercase letters (a–z) or digits, with hyphens or single underscores between them.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Visibility", selection: $isPrivate) {
                Text("Public").tag(false)
                Text("Private").tag(true)
            }.pickerStyle(.segmented)
            Text(isPrivate ? "Only invited members can join." : "Anyone on this team can find and join the channel.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .onAppear {
            if teams.contains(where: { $0.id == currentTeam }) { teamID = currentTeam }
            else if teams.count == 1 { teamID = teams[0].id }
        }
    }
}

struct NewDirectMessage: View {
    let store: ChatStore
    let open: (String) -> Void
    @State private var query = ""
    @State private var people: [MMUser] = []
    @State private var selected: [MMUser] = []
    @State private var loading = false
    @State private var errorText: String?

    var body: some View {
        ConversationCreation(store: store, title: "New direct message", action: "Open",
                             valid: !selected.isEmpty, create: { client, me in
            try await client.openDirectMessage(with: selected.map(\.id), userID: me.id)
        }, open: { open($0.id) }) {
            Text("Choose up to 7 people").font(.callout).foregroundStyle(.secondary)
            if !selected.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(selected) { user in
                            Button { selected.removeAll { $0.id == user.id } } label: {
                                HStack {
                                    Text(verbatim: "@\(user.username)")
                                    Image(systemName: "xmark.circle.fill")
                                }
                            }.help("Remove @\(user.username)")
                        }
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            TextField("Find someone by name or username", text: $query).textFieldStyle(.roundedBorder)
                .overlay(alignment: .trailing) { if loading { ProgressView().controlSize(.small) } }
            if let errorText { Text(errorText).foregroundStyle(.secondary) }
            List(people) { user in
                let checked = selected.contains { $0.id == user.id }
                Button {
                    if checked { selected.removeAll { $0.id == user.id } }
                    else { selected.append(user); query = "" }
                } label: {
                    HStack {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                        WorkspaceAvatar(name: user.displayName, id: user.id, size: 28, user: user.id)
                        Text(verbatim: user.displayName).fontWeight(.medium)
                        Text("@\(user.username)").foregroundStyle(.secondary)
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .disabled(!checked && (selected.count >= 7 || (!selected.isEmpty &&
                        (user.id == store.user?.id || selected.first?.id == store.user?.id))))
                    .accessibilityAddTraits(checked ? .isSelected : [])
            }.frame(height: 250)
        }
            .task(id: query) {
                let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
                people = store.users.values.filter { term.isEmpty || $0.username.localizedCaseInsensitiveContains(term) || $0.displayName.localizedCaseInsensitiveContains(term) }
                    .sorted { $0.displayName < $1.displayName }
                errorText = nil; loading = false
                guard !term.isEmpty, let client = store.client else { return }
                loading = true
                do {
                    try await Task.sleep(for: .milliseconds(220))
                    let found = try await client.searchPeople(term)
                    try Task.checkCancellation(); people = found
                } catch { if !Task.isCancelled { errorText = error.localizedDescription } }
                if !Task.isCancelled { loading = false }
            }
    }
}

struct ForwardFile: Identifiable { let id = UUID(); let lease: AttachmentOriginalLease }

struct ForwardAttachment: View {
    let store: ChatStore
    let file: URL
    @Environment(\.dismiss) private var dismiss
    @State private var channelID = ""
    @State private var text = ""
    @State private var busy = false
    @State private var errorText: String?
    @State private var stagingKey = UUID().uuidString

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Forward attachment").font(.title2.bold())
            Label(file.lastPathComponent, systemImage: "paperclip").lineLimit(2)
            ConversationPicker(channels: store.channels, selection: channelID) { channelID = $0 }
                .disabled(busy)
            TextField("Add a message (optional)", text: $text)
            if let errorText { Text(errorText).font(.callout).foregroundStyle(.secondary) }
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button("Send") { Task { await forward() } }.keyboardShortcut(.defaultAction).disabled(channelID.isEmpty || busy)
            }
        }.padding(18).frame(width: 400)
    }
    private func forward() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            if store.attachments.staged(for: stagingKey).isEmpty { try await store.attachments.stage(urls: [file], for: stagingKey) }
            _ = try await store.post(text: text, channelID: channelID, stagingKey: stagingKey)
            dismiss()
        } catch is BroadcastCancelled { return }
        catch { errorText = error.localizedDescription }
    }
}

struct WorkspaceSecondaryView: View {
    let store: ChatStore
    let route: JumpRoute
    var embedded = false
    var windowRoute: Binding<JumpRoute?>?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.attachmentWindow) private var attachmentWindow
    @State private var palette = false
    @State private var beside: JumpRoute?
    @State private var nextRoute: JumpRoute?
    @State private var scopedFiles: String?
    @State private var inspectedThread: String?
    @State private var forwarding: ForwardFile?

    private var currentRoute: JumpRoute { windowRoute?.wrappedValue ?? nextRoute ?? route }

    private func navigate(_ destination: JumpRoute) {
        inspectedThread = nil
        scopedFiles = nil
        if let windowRoute {
            windowRoute.wrappedValue = destination
        } else {
            nextRoute = destination
        }
    }

    var body: some View {
        if embedded { panes }
        else {
            panes.navigationHistory(at: WorkspacePlace(route: currentRoute, filesChannelID: scopedFiles, inspectedThread: inspectedThread)) { place in
                navigate(place.route)
                scopedFiles = place.filesChannelID
                inspectedThread = place.inspectedThread
            }
        }
    }

    private var panes: some View {
        WorkspacePanes(store: store, beside: $beside) {
            destination.messageReferenceNavigation(store: store, open: navigate)
        }
        .modifier(ConversationToolbar(store: store, route: currentRoute, thread: $inspectedThread,
                                      embedded: embedded, offersNewWindow: embedded, showFiles: { id in navigate(.files); scopedFiles = id },
                                      open: navigate))
        .onAppear {
            if let windowRoute, windowRoute.wrappedValue == nil { palette = true }
        }
        .resetAttachmentFocus(onChangeOf: currentRoute)
        .safeAreaInset(edge: .top) {
            if !embedded, let error = store.errorMessage {
                HStack {
                    Text(verbatim: error).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss", systemImage: "xmark", action: store.dismissError).labelStyle(.iconOnly)
                }.buttonStyle(.borderless).padding(8).background(.bar)
            }
        }
        .disabled(palette)
        .overlay {
            if palette {
                JumpOverlay(store: store, close: { palette = false }) { result, whereTo in
                    palette = false
                    switch whereTo {
                    case .current: navigate(result)
                    case .window: openWindow(id: "conversation", value: result)
                    case .beside: beside = result
                    }
                }
            }
        }
        .background {
            if !embedded {
                Button("Jump to") { palette.toggle() }.keyboardShortcut("k").frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
    }
    private var destination: some View {
        Group {
            switch currentRoute {
            case .inbox: InboxView(store: store, open: navigate, receivesExternalFocus: false)
            case .threads: InboxThreadsView(store: store, embedded: embedded, openThread: { navigate(.thread(containing: $0)) })
            case .files:
                AttachmentLibrary(store: store.attachments, channels: store.channels, users: store.users, resolveUsers: store.resolveUsers,
                                  channelID: scopedFiles,
                                  backToChannel: scopedFiles.map { id in { navigate(.channel(id)) } },
                                  jump: { navigate(.message(channelID: $0, postID: $1)) }, forward: { forwarding = ForwardFile(lease: $0) })
                    .id(scopedFiles)
            case .drafts: DraftsShelf(store: store, embedded: embedded, open: navigate)
            case .saved: SavedShelf(store: store, embedded: embedded) { navigate(.message(channelID: $0.channelID, postID: $0.id)) }
            case let .channel(id): channelScreen(id, post: nil)
            case let .message(id, post): channelScreen(id, post: post)
            case let .thread(id, root, reply):
                if let channel = store.channels.first(where: { $0.id == id }) {
                    ChannelThread(store: store, channel: channel, rootID: root, embedded: embedded, targetReplyID: reply)
                        .id(currentRoute)
                } else { unavailableChannel }
            case let .file(id, post, file):
                channelScreen(id, post: post)
                    .task(id: file) {
                        guard store.channels.contains(where: { $0.id == id }) else { return }
                        store.previewFile(file, channelID: id, in: attachmentWindow)
                    }
            }
        }.sheet(item: $forwarding) { file in ForwardAttachment(store: store, file: file.lease.url) }
    }
    @ViewBuilder private func channelScreen(_ id: String, post: String?) -> some View {
        if let channel = store.channels.first(where: { $0.id == id }) {
            ChannelScreen(store: store, channel: channel, independent: true, targetPostID: post,
                          inspectedThread: $inspectedThread).id(currentRoute)
        } else { unavailableChannel }
    }
    private var unavailableChannel: some View {
        ContentUnavailableView("Conversation unavailable", systemImage: "bubble.left")
    }
}
