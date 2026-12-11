import Accessibility
import MFlowCore
import SwiftUI

enum JumpRoute: Codable, Hashable {
    case inbox, threads, files, drafts, saved
    case channel(String)
    case message(channelID: String, postID: String)
    case thread(channelID: String, rootID: String)
    case file(channelID: String, postID: String, fileID: String)

    static func thread(containing post: MMPost) -> Self {
        .thread(channelID: post.channelID, rootID: post.rootID.isEmpty ? post.id : post.rootID)
    }
}

enum OpenLocation { case current, window, beside }

struct OpenConversationWindowButton: View {
    let route: JumpRoute
    var afterOpen: (() -> Void)? = nil
    @Environment(\.openWindow) private var openWindow

    private var title: LocalizedStringKey {
        if case .thread = route { return "Open Thread in New Window" }
        return "Open in New Window"
    }

    var body: some View {
        Button(title, systemImage: "macwindow.badge.plus") {
            openWindow(id: "conversation", value: route)
            afterOpen?()
        }
        .help(Text(title))
    }
}

struct ConversationView: View {
    let store: ChatStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.attachmentWindow) private var attachmentWindow
    @State private var palette = false
    @State private var composing = false
    @State private var confirmSignOut = false
    @State private var beside: JumpRoute?
    private let initialFileID: String?
    @State private var scopedFiles: String?
    @State private var inspectedThread: String?
    @State private var fileToPreview: PendingRoute?
    @Binding private var requestedRoute: PendingRoute?
    @State private var forwarding: ForwardFile?

    init(store: ChatStore, threadID: String? = nil, fileID: String? = nil, requestedRoute: Binding<PendingRoute?> = .constant(nil)) {
        self.store = store
        self.initialFileID = fileID
        _inspectedThread = State(initialValue: threadID)
        _requestedRoute = requestedRoute
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 180, ideal: 235, max: 320)
                .navigationTitle("CERN Mattermost")

        } detail: {
            VStack(spacing: 0) {
                if let message = store.errorMessage {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(verbatim: message).textSelection(.enabled)
                        Spacer()
                        if let team = store.retryTeamRead {
                            Button("Retry") { store.requestTeamRead(team) }
                                .disabled(store.isOffline || store.markingTeamRead)
                        }
                        Button("Dismiss", systemImage: "xmark", action: store.dismissError).labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless).padding(10).background(.orange.opacity(0.10))
                }
                HSplitView {
                    destination
                        .frame(minWidth: 310, maxWidth: .infinity, maxHeight: .infinity)
                    if let beside {
                        VStack(spacing: 0) {
                            HStack {
                                Label("Beside", systemImage: "rectangle.split.2x1")
                                Spacer()
                                Button("Close pane", systemImage: "xmark") { self.beside = nil }.labelStyle(.iconOnly)
                            }.foregroundStyle(.secondary).padding(10)
                            Divider()
                            WorkspaceSecondaryView(store: store, route: beside, embedded: true).id(beside)
                        }.frame(minWidth: 300, idealWidth: 410, maxWidth: .infinity)
                    }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .resetAttachmentFocus(onChangeOf: store.navigation)
        .disabled(palette)
        .overlay {
            if palette {
                JumpOverlay(store: store, close: { palette = false }, open: open)
            }
        }
        .alert("Discard unsent work and sign out?", isPresented: $confirmSignOut) {
            Button("Cancel", role: .cancel) {}
            Button("Discard and Sign Out", role: .destructive) { Task { await store.signOut() } }
        } message: {
            Text("Signing out removes " + (store.unsentSummary ?? "your unsent work") + " from this Mac.")
        }
        .sheet(isPresented: $composing) { NewDirectMessage(store: store) { id in open(.channel(id), .current) } }
        .sheet(item: Binding(get: { store.teamReadRequest }, set: { store.teamReadRequest = $0 })) { team in
            TeamReadConfirmation(store: store, team: team)
        }
        .sheet(item: $forwarding) { file in ForwardAttachment(store: store, file: file.url) }
        .onReceive(NotificationCenter.default.publisher(for: .mflowShowJumpPalette)) { _ in palette.toggle() }
        .onReceive(NotificationCenter.default.publisher(for: .mflowCompose)) { _ in composing = true }
        .background {
            Group {
                Button("Jump to", action: { palette.toggle() }).keyboardShortcut("k")
                Button("Inbox") { open(.inbox, .current) }.keyboardShortcut("1")
                Button("Refresh") { Task { await store.refresh() } }.keyboardShortcut("r")
            }.frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
        .onChange(of: requestedRoute, initial: true) { consumeRequestedRoute() }
        .onChange(of: store.channels) { consumeRequestedRoute() }
        .onChange(of: store.navigation) { _, new in
            if new != .files { scopedFiles = nil }
            if case .channel = new {} else { inspectedThread = nil }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Menu {
                    if store.isOffline { Text("Team actions unavailable offline") }
                    if store.workspaceTeams.isEmpty { Text("No teams available") }
                    ForEach(store.workspaceTeams) { team in
                        Button(team.markReadCommandTitle) { store.requestTeamRead(team) }
                            .disabled(store.isOffline || store.markingTeamRead)
                    }
                } label: {
                    Text("CERN Mattermost").font(.headline).lineLimit(1)
                }
                .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
                .accessibilityLabel("Workspace actions").accessibilityValue("CERN Mattermost")
                .help("Workspace actions")
                Spacer()
                Button("New direct message", systemImage: "square.and.pencil") { composing = true }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).keyboardShortcut("n", modifiers: [.command, .shift])
                    .help("New direct message")
            }.padding(.horizontal, 16).padding(.top, 11)
            Button { palette = true } label: {
                HStack { Image(systemName: "magnifyingglass"); Text("Jump to…"); Spacer(); Text("⌘K").font(.caption) }
                    .foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 8)
                    .background(.quaternary.opacity(0.55), in: .rect(cornerRadius: 8))
            }.buttonStyle(.plain).padding(.horizontal, 12).padding(.top, 9).padding(.bottom, 4)
            List(selection: Binding<WorkspaceDestination?>(
                get: { store.navigation },
                set: { value in
                    guard let value else { return }
                    scopedFiles = nil
                    inspectedThread = nil
                    store.navigate(value)
                }
            )) {
                Section {
                    shortcut("Inbox", "tray", .inbox, store.inbox.totalUnread)
                    shortcut("Threads", "bubble.left.and.bubble.right", .threads,
                             store.inbox.count(for: .thread))
                    shortcut("Files", "paperclip", .files)
                    shortcut("Drafts", "square.and.pencil", .drafts, store.draftChannelIDs.count)
                    shortcut("Saved", "bookmark", .saved)
                }
                if !followed.isEmpty {
                    Section("Following") { ForEach(followed) { channelRow($0) } }
                }
                if !direct.isEmpty {
                    Section("Direct messages") { ForEach(direct) { channelRow($0) } }
                }
                if !remaining.isEmpty {
                    Section("Channels") { ForEach(remaining) { channelRow($0) } }
                }
            }.listStyle(.sidebar)
        }.safeAreaInset(edge: .bottom, spacing: 0) {
            if let user = store.user {
                VStack(spacing: 0) {
                    Divider()
                    HStack {
                        WorkspaceAvatar(name: user.displayName, id: user.id, size: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: user.displayName).fontWeight(.medium).lineLimit(1)
                            Text(store.teamReadStatus ?? connectionDescription).font(.caption).foregroundStyle(.secondary)
                                .task(id: store.teamReadStatus) {
                                    guard let status = store.teamReadStatus else { return }
                                    AccessibilityNotification.Announcement(status).post()
                                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                                    if !store.markingTeamRead, store.teamReadStatus == status { store.teamReadStatus = nil }
                                }
                        }
                        Spacer()
                        Menu {
                            SettingsLink { Label("Settings", systemImage: "gearshape") }
                            Button("Sign out") {
                                if store.unsentSummary != nil { confirmSignOut = true }
                                else { Task { await store.signOut() } }
                            }
                        } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).fixedSize().help("Account and settings")
                    }.padding(12)
                }.background(.bar)
            }
        }
    }

    private var connectionDescription: String {
        if store.queuedCount > 0 { return "\(store.isOffline ? "Offline" : "Syncing") · \(store.queuedCount) queued" }
        return store.isConnected ? "Live" : (store.isOffline ? "Offline" : "Connecting…")
    }
    private var followed: [MMChannel] {
        store.channels.filter { !$0.isDM && store.inbox.level(for: $0) == .everything }.sorted(by: channelOrder)
    }
    private var direct: [MMChannel] {
        store.channels.filter(\.isDM).sorted { $0.lastPostAt > $1.lastPostAt }
    }
    private var remaining: [MMChannel] {
        store.channels.filter { !$0.isDM && store.inbox.level(for: $0) != .everything }.sorted { a, b in
            let mutedA = store.inbox.level(for: a) == .muted
            let mutedB = store.inbox.level(for: b) == .muted
            return mutedA == mutedB ? channelOrder(a, b) : !mutedA
        }
    }
    private func channelOrder(_ a: MMChannel, _ b: MMChannel) -> Bool {
        a.workspaceTitle.localizedStandardCompare(b.workspaceTitle) == .orderedAscending
    }
    private func shortcut(_ title: String, _ symbol: String, _ route: WorkspaceDestination, _ count: Int = 0) -> some View {
        HStack { Label(title, systemImage: symbol); Spacer(); if count > 0 { Text(count.formatted()).monospacedDigit().font(.caption.weight(.semibold)) } }
            .tag(route)
    }
    private func channelRow(_ channel: MMChannel) -> some View {
        let level = store.inbox.level(for: channel)
        let unread = store.inbox.unread(in: channel)
        let mentions = store.inbox.mentions(in: channel)
        let counted = channel.isDM || level == .everything
        let muted = !channel.isDM && level == .muted
        let duplicate = !channel.isDM && store.channels.contains { $0.id != channel.id && $0.workspaceTitle == channel.workspaceTitle }
        return HStack(spacing: 7) {
            if channel.isDM { WorkspaceAvatar(name: channel.workspaceTitle, id: channel.id, size: 17) }
            else { Image(systemName: channel.type == "P" ? "lock" : "number").foregroundStyle(.secondary).frame(width: 17) }
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: channel.workspaceTitle).lineLimit(1).fontWeight(unread > 0 && !muted && level != .quiet ? .semibold : .regular)
                if duplicate { Text(verbatim: channel.teamDisplayName ?? channel.teamID).font(.caption2).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if counted && unread > 0 { Text(unread.formatted()).font(.caption.weight(.semibold)).monospacedDigit() }
            else if !muted && mentions > 0 { Text(mentions.formatted()).font(.caption2.bold()).foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 2).background(.orange, in: Capsule()) }
        }.tag(WorkspaceDestination.channel(channel.id)).opacity(muted ? 0.50 : 1)
            .contextMenu {
                OpenConversationWindowButton(route: .channel(channel.id))
                Button("Open Beside") { open(.channel(channel.id), .beside) }
            }
    }

    @ViewBuilder private var destination: some View {
        switch store.navigation {
        case .inbox:
            InboxView(store: store, open: { open($0, .current) })
        case .threads:
            InboxThreadsView(store: store, openThread: openThread)
        case .files:
            AttachmentLibrary(store: store.attachments, channels: store.channels, users: store.users, channelID: scopedFiles, initialFileID: initialFileID,
                              jump: { open(.message(channelID: $0, postID: $1), .current) },
                              forward: { forwarding = ForwardFile(url: $0) })
        case .drafts:
            DraftsShelf(store: store) { open($0, .current) }
        case .saved:
            SavedShelf(store: store) { open(.message(channelID: $0.channelID, postID: $0.id), .current) }
        case let .channel(id):
            if let channel = store.channels.first(where: { $0.id == id }) {
                ChannelScreen(store: store, channel: channel, independent: false, targetPostID: store.jumpPostID,
                              inspectedThread: $inspectedThread, showFiles: { scopedFiles = id; store.navigate(.files) })
                    .id(channel.id)
                    .task(id: fileToPreview?.id) {
                        guard let request = fileToPreview, case let .file(channelID, _, fileID) = request.route,
                              channelID == channel.id else { return }
                        fileToPreview = nil
                        store.previewFile(fileID, channelID: channelID, in: attachmentWindow)
                    }
            } else { ContentUnavailableView("Conversation unavailable", systemImage: "bubble.left") }
        }
    }

    private func consumeRequestedRoute() {
        guard let request = requestedRoute, !store.channels.isEmpty else { return }
        requestedRoute = nil
        open(request.route, .current)
    }

    private func openThread(_ post: MMPost) { open(.thread(containing: post), .current) }

    private func open(_ route: JumpRoute, _ location: OpenLocation) {
        palette = false
        switch location {
        case .window: openWindow(id: "conversation", value: route); return
        case .beside: beside = route; return
        case .current: break
        }
        inspectedThread = nil
        fileToPreview = nil
        switch route {
        case .inbox: store.navigate(.inbox)
        case .threads: store.navigate(.threads)
        case .files: scopedFiles = nil; store.navigate(.files)
        case .drafts: store.navigate(.drafts)
        case .saved: store.navigate(.saved)
        case let .channel(id): store.navigate(.channel(id))
        case let .message(channelID, postID): store.jump(channelID: channelID, postID: postID)
        case let .thread(channelID, rootID):
            guard store.channels.contains(where: { $0.id == channelID }) else { return }
            inspectedThread = rootID
            store.jump(channelID: channelID, postID: rootID)
        case let .file(channelID, postID, _):
            guard store.channels.contains(where: { $0.id == channelID }) else { return }
            fileToPreview = PendingRoute(route: route)
            store.jump(channelID: channelID, postID: postID)
        }
    }
}

private struct TeamReadConfirmation: View {
    let store: ChatStore
    let team: WorkspaceTeam
    @Environment(\.dismiss) private var dismiss
    @State private var preview: (plan: MMTeamReadPlan, client: MattermostClient)?
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mark \(team.name) as read?").font(.headline)
            if let preview {
                let plan = preview.plan
                if plan.isEmpty { Text("This team is already caught up.") }
                else {
                    Text("^[\(plan.channelCount) unread channel](inflect: true) and ^[\(plan.threadCount) unread followed thread](inflect: true).")
                    Text("This marks the whole team as read on your devices, including muted channels and items you kept unread. Direct and group messages keep their own read state.")
                        .foregroundStyle(.secondary)
                }
            } else if let failure {
                Text(verbatim: failure).textSelection(.enabled)
                Button("Retry") { self.failure = nil; attempt += 1 }
            } else { ProgressView("Checking unread activity…").controlSize(.small) }
            HStack {
                Spacer()
                Button(preview?.plan.isEmpty == true ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if let preview, !preview.plan.isEmpty {
                    Button("Mark as Read") {
                        dismiss()
                        Task { await store.markTeamRead(preview.plan, team: team, using: preview.client) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.isOffline || store.client !== preview.client)
                }
            }
        }
        .padding(20).frame(width: 400)
        .task(id: attempt) {
            guard let client = store.client, let user = store.user else { dismiss(); return }
            do {
                let plan = try await client.prepareTeamRead(team.id, userID: user.id)
                guard !Task.isCancelled, store.client === client else { return }
                preview = (plan, client)
            } catch {
                if !Task.isCancelled, store.client === client { failure = error.localizedDescription }
            }
        }
    }
}

@MainActor extension ChatStore {
    func previewFile(_ fileID: String, channelID: String, in window: AttachmentWindowState?) {
        Task {
            guard let client else { return }
            do {
                let file: MMFile
                if let record = attachments.records[fileID] { file = record.file }
                else { file = try await client.fileInfo(fileID) }
                guard self.client === client else { return }
                var context = cachedPosts(in: channelID).flatMap(\.files)
                if !context.contains(where: { $0.id == fileID }) { context.append(file) }
                attachments.quickLook(file, among: context, in: window)
            } catch { if self.client === client { showError(error) } }
        }
    }
}

extension MMChannel {
    var isDM: Bool { type == "D" || type == "G" }
    var workspaceTitle: String { displayName.isEmpty ? name : displayName }
    var channelSymbol: String { isDM ? "person.2" : (type == "P" ? "lock" : "number") }
}

struct WorkspaceAvatar: View {
    let name: String
    let id: String
    let size: CGFloat
    var body: some View {
        let colors: [Color] = [.teal, .purple, .indigo, .blue, .pink, .brown]
        let tint = colors[id.utf8.reduce(0) { ($0 + Int($1)) % colors.count }]
        let words = name.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        let initials = words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
        Text(verbatim: initials.isEmpty ? "?" : initials)
            .font(.system(size: size * 0.37, weight: .semibold, design: .rounded))
            .foregroundStyle(.white).frame(width: size, height: size).background(tint, in: Circle())
            .accessibilityHidden(true)
    }
}
