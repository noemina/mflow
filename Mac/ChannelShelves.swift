import MFlowCore
import SwiftUI

struct DraftsShelf: View {
    let store: ChatStore
    let open: (JumpRoute) -> Void

    var body: some View {
        Group {
            if store.draftChannelIDs.isEmpty && store.queuedMessages.isEmpty {
                ContentUnavailableView("No drafts", systemImage: "square.and.pencil", description: Text("Unsent messages will appear here."))
            } else {
                List {
                    if let error = store.draftSyncError {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                    }
                    if !store.queuedMessages.isEmpty {
                        Section("Outbox") {
                            ForEach(store.queuedMessages) { item in
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(title(item.channelID)).fontWeight(.semibold)
                                        Text(verbatim: item.text.isEmpty ? item.files.map(\.name).joined(separator: ", ") : item.text).lineLimit(3)
                                        Text(item.failure ?? "Waiting to send").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if item.failure != nil { Button("Retry") { Task { await store.retryQueued(item.id) } } }
                                    Button("Discard", role: .destructive) { store.discardQueued(item.id) }
                                }.padding(.vertical, 3)
                            }
                        }
                    }
                    if !store.draftChannelIDs.isEmpty {
                        Section("Unsent drafts") {
                            ForEach(store.draftChannelIDs, id: \.self) { id in
                                let pieces = id.split(separator: ":", maxSplits: 1).map(String.init)
                                let channelID = pieces.first ?? id
                                let isThread = pieces.count == 2
                                let staged = store.attachments.staged(for: id)
                                Button {
                                    open(isThread ? .thread(channelID: channelID, rootID: pieces[1]) : .channel(channelID))
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text((isThread ? "Thread in " : "") + title(channelID)).fontWeight(.semibold)
                                        if !store.draftText(in: id).isEmpty {
                                            Text(verbatim: store.draftText(in: id)).lineLimit(3).foregroundStyle(.secondary)
                                        }
                                        if !store.draftFileIDs(in: id).isEmpty {
                                            Label("\(store.draftFileIDs(in: id).count) attached from Mattermost", systemImage: "paperclip").font(.caption)
                                        }
                                        if !staged.isEmpty { Label(staged.map(\.name).joined(separator: ", "), systemImage: "paperclip").font(.caption) }
                                    }.padding(.vertical, 3)
                                }.buttonStyle(.plain)
                                if let conflict = store.draftConflicts[id] {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(conflict.remote == nil ? "This draft was deleted on Mattermost." : "This draft also changed on Mattermost.")
                                        if let remote = conflict.remote {
                                            Text(verbatim: remote.message).foregroundStyle(.secondary).lineLimit(3)
                                        }
                                        HStack {
                                            Button("Keep Mac version") { store.resolveDraftConflict(in: id, keepLocal: true) }
                                            Button("Use Mattermost version") { store.resolveDraftConflict(in: id, keepLocal: false) }
                                        }
                                    }.font(.caption)
                                }
                            }
                        }
                    }
                }
            }
        }.navigationTitle("Drafts")
    }
    private func title(_ id: String) -> String { store.channels.first { $0.id == id }?.workspaceTitle ?? "Conversation" }
}

struct SavedShelf: View {
    let store: ChatStore
    var embedded = false
    let open: (MMPost) -> Void
    @State private var posts: [MMPost] = []
    @State private var reload = 0
    @State private var loading = true
    @State private var errorText: String?
    @State private var scope = Scope.all
    @State private var query = ""

    private enum Scope { case all, direct, channels }

    private func matches(_ post: MMPost, text: String) -> Bool {
        let channel = store.channel(withID: post.channelID)
        if scope == .direct && channel?.isDM != true { return false }
        if scope == .channels && channel?.isDM != false { return false }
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
        let pills = HStack(spacing: 6) {
            WorkspaceFilterPill(title: String(localized: "All"), count: posts.count, selected: scope == .all) { scope = .all }
            WorkspaceFilterPill(title: String(localized: "Direct"), count: direct, selected: scope == .direct) { scope = .direct }
            WorkspaceFilterPill(title: String(localized: "Channels"), count: channels, selected: scope == .channels) { scope = .channels }
        }
        return HStack {
            ScrollView(.horizontal) { pills }.scrollIndicators(.hidden)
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
    @State private var hovered = false

    private var name: String {
        store.users[post.userID]?.displayName ?? store.inbox.authors[post.userID]?.displayName ?? String(localized: "Member")
    }

    var body: some View {
        let channel = store.channel(withID: post.channelID)
        let shape = RoundedRectangle(cornerRadius: 12)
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
        .background(.quaternary.opacity(hovered ? 0.6 : 0.35), in: shape)
        .overlay { shape.strokeBorder(.quaternary) }
        .contentShape(shape)
        .onTranscriptHover { hovered = $0 }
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

struct NewDirectMessage: View {
    let store: ChatStore
    let open: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var people: [MMUser] = []
    @State private var loading = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("New direct message").font(.title2.bold())
            TextField("Find someone by name or username", text: $query).textFieldStyle(.roundedBorder)
            if let errorText { Text(errorText).foregroundStyle(.secondary) }
            if loading { ProgressView().controlSize(.small) }
            List(people) { user in
                Button {
                    Task {
                        guard let client = store.client, let me = store.user else { return }
                        do {
                            let channel = try await client.openDirectMessage(with: user.id, userID: me.id)
                            await store.reloadChannels()
                            open(channel.id)
                            dismiss()
                        } catch { errorText = error.localizedDescription }
                    }
                } label: {
                    HStack {
                        WorkspaceAvatar(name: user.displayName, id: user.id, size: 28, user: user.id)
                        HStack {
                            Text(verbatim: user.displayName).fontWeight(.medium)
                            Text("@\(user.username)").foregroundStyle(.secondary)
                        }.authorLink(user.id)
                    }
                }.buttonStyle(.plain)
            }
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(18).frame(minWidth: 380, minHeight: 310)
            .messageReferenceNavigation(store: store) { route in
                if case .channel(let id) = route { open(id); dismiss() }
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
            Picker("Conversation", selection: $channelID) {
                Text("Choose a conversation…").tag("")
                ForEach(store.channels) { channel in Text(channel.workspaceTitle).tag(channel.id) }
            }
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
        HSplitView {
            destination
                .messageReferenceNavigation(store: store, open: navigate)
                .frame(minWidth: 270, maxWidth: .infinity, maxHeight: .infinity)
            if let beside {
                VStack(spacing: 0) {
                    HStack {
                        Text("Beside"); Spacer()
                        Button("Close pane", systemImage: "xmark") { self.beside = nil }.labelStyle(.iconOnly)
                    }.padding(8)
                    Divider()
                    WorkspaceSecondaryView(store: store, route: beside, embedded: true).id(beside)
                }.frame(minWidth: 270, idealWidth: 380)
            }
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
                AttachmentLibrary(store: store.attachments, channels: store.channels, users: store.users, channelID: scopedFiles,
                                  backToChannel: scopedFiles.map { id in { navigate(.channel(id)) } },
                                  jump: { navigate(.message(channelID: $0, postID: $1)) }, forward: { forwarding = ForwardFile(lease: $0) })
                    .id(scopedFiles)
            case .drafts: DraftsShelf(store: store, open: navigate)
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
