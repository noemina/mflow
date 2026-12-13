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
    let open: (MMPost) -> Void
    @State private var posts: [MMPost] = []
    @State private var page = 0
    @State private var more = false
    @State private var loading = false
    @State private var errorText: String?

    var body: some View {
        Group {
            if posts.isEmpty && loading { ProgressView("Loading saved messages…") }
            else if let errorText, posts.isEmpty {
                ContentUnavailableView {
                    Label("Couldn’t load saved messages", systemImage: "bookmark")
                } description: { Text(errorText) } actions: { Button("Retry") { Task { await load(reset: true) } } }
            } else if posts.isEmpty { ContentUnavailableView("No saved messages", systemImage: "bookmark", description: Text("Choose Save Message from a message’s menu.")) }
            else {
                List {
                    ForEach(posts) { post in
                        Button { open(post) } label: {
                            VStack(alignment: .leading) {
                                Text(store.channels.first { $0.id == post.channelID }?.workspaceTitle ?? "Conversation")
                                    .font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
                                CompactPost(post: post, store: store)
                            }
                        }.buttonStyle(.plain).contextMenu {
                            Button("Remove from Saved") { Task {
                                guard let me = store.user, let client = store.client else { return }
                                do { try await client.setSaved(false, postID: post.id, userID: me.id); posts.removeAll { $0.id == post.id } }
                                catch { store.showError(error) }
                            } }
                        }
                    }
                    if more { Button("Load more") { Task { await load(reset: false) } }.disabled(loading) }
                }
            }
        }.navigationTitle("Saved").task { await load(reset: true) }
    }
    private func load(reset: Bool) async {
        guard let client = store.client, let me = store.user, !loading else { return }
        loading = true; defer { loading = false }
        do {
            let next = reset ? 0 : page + 1
            let received = try await client.savedMessages(userID: me.id, page: next)
            try Task.checkCancellation()
            page = next; more = received.count == 60
            let existing = reset ? Set<String>() : Set(posts.map(\.id))
            posts = (reset ? [] : posts) + received.filter { !existing.contains($0.id) }
            errorText = nil
            await store.resolveAuthors(received)
        } catch { if !Task.isCancelled { errorText = error.localizedDescription } }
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
            case .threads: InboxThreadsView(store: store, openThread: { navigate(.thread(containing: $0)) })
            case .files:
                AttachmentLibrary(store: store.attachments, channels: store.channels, users: store.users, channelID: scopedFiles,
                                  backToChannel: scopedFiles.map { id in { navigate(.channel(id)) } },
                                  jump: { navigate(.message(channelID: $0, postID: $1)) }, forward: { forwarding = ForwardFile(lease: $0) })
                    .id(scopedFiles)
            case .drafts: DraftsShelf(store: store, open: navigate)
            case .saved: SavedShelf(store: store) { navigate(.message(channelID: $0.channelID, postID: $0.id)) }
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
