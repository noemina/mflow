import MFlowCore
import SwiftUI

struct ConversationView: View {
    let store: ChatStore
    @State private var search = ""

    private var selectedChannel: MMChannel? {
        store.channels.first { $0.id == store.selectedID }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationTitle("CERN Mattermost")
                .navigationSplitViewColumnWidth(min: 200, ideal: 250, max: 360)
        } detail: {
            VStack(spacing: 0) {
                if let error = store.errorMessage {
                    errorBanner(error)
                }

                if let channel = selectedChannel {
                    timeline(for: channel)
                    Divider()
                    composer(for: channel)
                } else {
                    ContentUnavailableView(
                        "Select a conversation", systemImage: "bubble.left.and.bubble.right",
                        description: Text("Choose a channel or direct message from the sidebar.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(selectedChannel?.title ?? "MFlow")
            .navigationSubtitle(selectedChannel?.subtitle ?? "")
            .toolbar {
                Button {
                    Task { await store.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r")
                .disabled(store.isLoadingChannels || store.isLoadingPosts)
                .help("Refresh conversations and messages (⌘R)")
            }
        }
    }

    private var sidebar: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let direct = store.channels.filter { $0.isDirect && $0.matches(query) }
            .sorted { $0.lastPostAt > $1.lastPostAt }
        let teams = Dictionary(grouping: store.channels.filter { !$0.isDirect }, by: \.teamID)
        let sections = teams.compactMap { teamID, channels -> TeamSection? in
            let matched = channels.filter { $0.matches(query) }.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            guard let first = matched.first else { return nil }
            let title = teams.count > 1 && !first.teamName.isEmpty ? first.teamName : "Channels"
            return TeamSection(id: teamID, title: title, channels: matched)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let selection = Binding<String?>(
            get: { store.selectedID },
            set: { if let id = $0 { store.select(id) } }
        )

        return List(selection: selection) {
            if !direct.isEmpty {
                Section("Direct messages") {
                    ForEach(direct, id: \.id) { channelRow($0) }
                }
            }
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.channels, id: \.id) { channelRow($0) }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $search, placement: .sidebar, prompt: "Find a conversation or team")
        .overlay {
            if direct.isEmpty && sections.isEmpty {
                if store.isLoadingChannels {
                    ProgressView("Loading conversations…")
                } else {
                    Text(query.isEmpty ? "No conversations yet" : "No matching conversations")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 9) {
                    if let user = store.user {
                        Avatar(name: user.displayName, id: user.id, size: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: user.displayName)
                                .fontWeight(.medium)
                                .lineLimit(1)
                            Text(verbatim: "@" + user.username)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 2)
                    Button {
                        Task { await store.signOut() }
                    } label: {
                        Label("Sign out", systemImage: "rectangle.portrait.and.arrow.right")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("Sign out of CERN Mattermost")
                }
                .padding(12)
            }
            .background(.bar)
        }
    }

    private func channelRow(_ channel: MMChannel) -> some View {
        Label {
            Text(verbatim: channel.title)
                .lineLimit(1)
        } icon: {
            Image(systemName: channel.symbol)
        }
        .tag(channel.id)
        .help(channel.title)
    }

    @ViewBuilder
    private func timeline(for channel: MMChannel) -> some View {
        if store.posts.isEmpty {
            if store.isLoadingPosts {
                ProgressView("Loading messages…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("No messages yet", systemImage: "bubble.left",
                                       description: Text("Messages in this conversation will appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            MessageTimeline(store: store)
                .id(channel.id)
        }
    }

    private func composer(for channel: MMChannel) -> some View {
        @Bindable var store = store
        let canSend = !store.isSending && !store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return HStack(spacing: 10) {
            TextField("Message \(channel.title)", text: $store.draft)
                .textFieldStyle(.plain)
                .onSubmit { if canSend { Task { await store.send() } } }
            Button {
                Task { await store.send() }
            } label: {
                if store.isSending {
                    ProgressView().controlSize(.small).accessibilityLabel("Sending message")
                } else {
                    Label("Send", systemImage: "arrow.up.circle.fill")
                        .labelStyle(.iconOnly)
                        .font(.title2)
                        .symbolRenderingMode(.hierarchical)
                }
            }
            .buttonStyle(.borderless)
            .disabled(!canSend)
            .help("Send message (Return)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary) }
        .padding(12)
        .background(.bar)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(verbatim: message).textSelection(.enabled)
            Spacer()
            Button { store.dismissError() } label: {
                Label("Dismiss error", systemImage: "xmark").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
        }
        .padding(12)
        .background(.orange.opacity(0.1))
    }
}

private struct TeamSection: Identifiable {
    let id: String
    let title: String
    let channels: [MMChannel]
}

private struct MessageTimeline: View {
    let store: ChatStore
    @State private var nearBottom = true
    @State private var hasNewMessages = false

    private enum Anchor { case end }

    var body: some View {
        let posts = store.posts
        return ScrollViewReader { reader in
            GeometryReader { viewport in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if store.canLoadOlder || store.isLoadingOlder {
                            Button(store.isLoadingOlder ? "Loading…" : "Load older messages") {
                                let first = store.posts.first?.id
                                let channelID = store.selectedID
                                Task {
                                    await store.loadOlder()
                                    if store.selectedID == channelID, let first, first != store.posts.first?.id {
                                        reader.scrollTo(first, anchor: .top)
                                    }
                                }
                            }
                            .disabled(store.isLoadingOlder)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 14)
                        }
                        ForEach(Array(posts.enumerated()), id: \.element.id) { index, post in
                            VStack(alignment: .leading, spacing: 0) {
                                if index == 0 || !Calendar.current.isDate(posts[index - 1].createdAt,
                                                                          inSameDayAs: post.createdAt) {
                                    dayDivider(post.createdAt)
                                }
                                messageRow(post)
                            }
                            .id(post.id)
                        }
                        Color.clear.frame(height: 10).id(Anchor.end)
                    }
                    .padding(.horizontal, 20)
                    .background {
                        GeometryReader { content in
                            Color.clear.preference(key: BottomPosition.self,
                                                   value: content.frame(in: .named("timeline")).maxY)
                        }
                    }
                }
                .coordinateSpace(name: "timeline")
                .onPreferenceChange(BottomPosition.self) { bottom in
                    nearBottom = bottom - viewport.size.height < 80
                    if nearBottom { hasNewMessages = false }
                }
                .onChange(of: store.posts.last?.id, initial: true) { oldID, newID in
                    guard let newID else { return }
                    if oldID == nil || oldID == newID || nearBottom {
                        reader.scrollTo(Anchor.end, anchor: .bottom)
                    } else {
                        hasNewMessages = true
                    }
                }
                .overlay(alignment: .bottom) {
                    if hasNewMessages {
                        Button {
                            reader.scrollTo(Anchor.end, anchor: .bottom)
                        } label: {
                            Label("New messages", systemImage: "arrow.down")
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.bottom, 8)
                    }
                }
            }
        }
    }

    private func messageRow(_ post: MMPost) -> some View {
        let name = store.users[post.userID]?.displayName ?? (post.userID.isEmpty ? "System" : "Unknown user")
        return HStack(alignment: .top, spacing: 10) {
            Avatar(name: name, id: post.userID, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: name).fontWeight(.semibold)
                    Text(post.createdAt, style: .time)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if post.message.isEmpty {
                    Text("Non-text message").italic().foregroundStyle(.secondary)
                } else {
                    Text(verbatim: post.message)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
    }

    private func dayDivider(_ date: Date) -> some View {
        HStack(spacing: 10) {
            Rectangle().fill(.quaternary).frame(height: 1)
            Text(date.formatted(date: .complete, time: .omitted))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle().fill(.quaternary).frame(height: 1)
        }
        .padding(.vertical, 12)
    }
}

private struct BottomPosition: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct Avatar: View {
    let name: String
    let id: String
    let size: CGFloat

    var body: some View {
        let colors: [Color] = [.blue, .purple, .teal, .indigo, .pink, .brown]
        let tint = colors[id.utf8.reduce(0) { ($0 + Int($1)) % colors.count }]
        let initials = name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
        Text(verbatim: initials.uppercased())
            .font(.system(size: size * 0.37, weight: .semibold, design: .rounded))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: size * 0.28))
            .accessibilityHidden(true)
    }
}

private extension MMChannel {
    var isDirect: Bool { type == "D" || type == "G" }
    var title: String { displayName.isEmpty ? name : displayName }
    var teamName: String {
        if let teamDisplayName, !teamDisplayName.isEmpty { return teamDisplayName }
        return teamID
    }
    var subtitle: String { isDirect || teamName.isEmpty ? kind : "\(kind) · \(teamName)" }
    func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query) ||
            name.localizedCaseInsensitiveContains(query) ||
            (!isDirect && teamName.localizedCaseInsensitiveContains(query))
    }
    var kind: String {
        switch type {
        case "D": "Direct message"
        case "G": "Group message"
        case "P": "Private channel"
        default: "Public channel"
        }
    }
    var symbol: String {
        switch type {
        case "D": "person"
        case "G": "person.2"
        case "P": "lock"
        default: "number"
        }
    }
}
