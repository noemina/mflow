import AppKit
import HighlightSwift
import MFlowCore
import SwiftUI

struct UnreadMessagesDivider: View {
    static func firstUnread(in posts: [MMPost], after boundary: Date?, excluding rootID: String? = nil) -> MMPost? {
        // A never-opened channel starts at the bottom. A known unread thread with a zero
        // cursor starts at its first reply, even if its complete history arrived after opening.
        guard let boundary, rootID != nil || boundary.timeIntervalSince1970 > 0 else { return nil }
        return posts.first { $0.id != rootID && $0.createdAt > boundary }
    }

    var body: some View {
        HStack(spacing: 8) {
            line
            Text("New messages")
                .font(.caption.weight(.semibold)).fixedSize()
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.13), in: Capsule())
            line
        }
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .accessibilityElement(children: .ignore).accessibilityLabel("Unread messages start here")
    }

    private var line: some View {
        Capsule().fill(Color.accentColor.opacity(0.8)).frame(height: 1.5)
    }
}

struct CompactPost: View {
    let post: MMPost
    let store: ChatStore

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: store.users[post.userID]?.displayName ?? "Member").authorLink(post.userID).fontWeight(.semibold)
                Text(post.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            Group {
                if post.message.isEmpty { Text(verbatim: post.files.first?.name ?? "Attachment") }
                else { MessageText(source: post.message) }
            }.lineLimit(3).multilineTextAlignment(.leading)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
    }
}

private struct MessageRowLayout: ViewModifier {
    let grouped: Bool
    let author: String
    let userID: String

    func body(content: Content) -> some View {
        content
            // Reserve the fixed avatar column without measuring the whole message
            // at the minimum and maximum widths of a horizontal stack.
            .frame(maxWidth: .infinity, minHeight: grouped ? 1 : 30, alignment: .topLeading)
            .padding(.leading, 39)
            .overlay(alignment: .topLeading) {
                if !grouped { WorkspaceAvatar(name: author, id: userID, size: 30, user: userID) }
            }
            .padding(EdgeInsets(top: grouped ? 2 : 7, leading: 10, bottom: grouped ? 2 : 4, trailing: 10))
            .frame(minHeight: 23)
    }
}

extension TranscriptItem {
    static func queued(_ entry: QueuedMessage, after prior: MMPost?, store: ChatStore) -> TranscriptItem {
        let userID = store.user?.id ?? ""
        let pending = MMPost(pendingID: entry.id, channelID: entry.channelID, userID: userID,
                             message: entry.text, rootID: entry.rootID, createdAt: .now)
        let grouped = pending.groups(with: prior) && store.isDelivering(entry.id)
        return TranscriptItem(.queued(entry.id), grouped: grouped) {
            QueuedTranscriptRow(entry: entry, store: store, grouped: grouped, showsAvatar: false)
                .modifier(MessageRowLayout(grouped: grouped, author: store.user?.displayName ?? "You", userID: userID))
        }
    }
}

struct QueuedTranscriptRow: View {
    let entry: QueuedMessage
    let store: ChatStore
    var grouped = false
    var showsAvatar = true

    var body: some View {
        let name = store.user?.displayName ?? "You"
        HStack(alignment: .top, spacing: 10) {
            if showsAvatar { WorkspaceAvatar(name: name, id: store.user?.id ?? "", size: 30, user: store.user?.id) }
            VStack(alignment: .leading, spacing: 4) {
                if !grouped {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: name).fontWeight(.semibold).authorLink(store.user?.id ?? "")
                        Text(store.isDelivering(entry.id) ? "Sending…" : entry.failure ?? "Waiting to send")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !entry.text.isEmpty { ChannelMarkdown(text: entry.text) }
                ForEach(entry.files) { file in Label(file.name, systemImage: "paperclip").font(.callout) }
                if !entry.remoteFileIDs.isEmpty {
                    Label("^[\(entry.remoteFileIDs.count) attachment](inflect: true)", systemImage: "paperclip").font(.callout)
                }
            }
        }
        .overlay(alignment: .leading) {
            if grouped {
                Image(systemName: "clock").font(.caption2).foregroundStyle(.secondary)
                    .offset(x: -21).accessibilityLabel("Sending")
            }
        }
    }
}

enum PostAction {
    case react(String, add: Bool), save, pin, edit, delete
}

struct PostActions {
    let savedIDs: Set<String>
    let active: Bool
    let perform: @MainActor (PostAction, MMPost) -> Void
}

/// Release the editor, attachment focus and thumbnail leases while keeping
/// the same space in the scroll view. Only the active transcript needs them.
struct TranscriptAccessory<Content: View>: View {
    let active: Bool
    @ViewBuilder let content: () -> Content
    @State private var height: CGFloat = 0

    var body: some View {
        if active {
            content().onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        } else {
            Color.clear.frame(height: height)
        }
    }
}

extension EnvironmentValues {
    @Entry var postActions: PostActions? = nil
}

/// Keep message actions and the composer's edit buffer scoped to this transcript.
struct TranscriptActions: ViewModifier {
    let store: ChatStore
    var active = true
    let refresh: () async -> Void
    let report: (String) -> Void
    @State private var savedIDs: Set<String> = []
    @State private var focus = ComposerFocus()
    @State private var edit = ComposerMessageEdit()
    @State private var deleting: MMPost?

    func body(content: Content) -> some View {
        content
            .environment(\.postActions, PostActions(savedIDs: savedIDs, active: active, perform: perform))
            .environment(\.messageEdit, edit)
            .environment(\.composerFocus, active ? focus : nil)
            .background {
                // Empty conversations and gaps outside the native transcript.
                if active {
                    Color.clear.contentShape(Rectangle()).onTapGesture { focus.focus() }
                }
            }
            .onChange(of: active) { _, visible in
                if !visible {
                    if edit.post != nil { edit = ComposerMessageEdit() }
                    deleting = nil
                }
            }
            .task(id: active) {
                guard active, let client = store.client, let user = store.user,
                      let ids = try? await client.savedPostIDs(userID: user.id),
                      !Task.isCancelled, store.client === client else { return }
                savedIDs = ids
            }
            .confirmationDialog("Delete this message?", isPresented: Binding(get: { deleting != nil },
                set: { if !$0 { deleting = nil } }), presenting: deleting) { post in
                Button("Delete", role: .destructive) { mutate { try await $0.deleteMessage(post.id) } }
            }
    }

    private func perform(_ action: PostAction, on post: MMPost) {
        guard active, let me = store.user else { return }
        switch action {
        case let .react(name, add):
            mutate { _ in try await store.react(name, on: post, added: add) }
        case .save:
            mutate { client in
                let saved = try await client.savedPostIDs(userID: me.id)
                let add = !saved.contains(post.id)
                try await client.setSaved(add, postID: post.id, userID: me.id)
                if add { savedIDs.insert(post.id) } else { savedIDs.remove(post.id) }
            }
        case .pin: mutate { try await $0.setPinned(!post.isPinned, postID: post.id) }
        case .edit: edit.begin(post)
        case .delete: deleting = post
        }
    }

    private func mutate(_ operation: @escaping @MainActor (MattermostClient) async throws -> Void) {
        guard let client = store.client else { return }
        Task {
            do {
                try await operation(client)
                if store.client === client { await refresh() }
            } catch { if store.client === client { report(error.localizedDescription) } }
        }
    }
}

struct ChannelMessageRow: View {
    let post: MMPost
    let channel: MMChannel
    let context: [MMPost]
    let store: ChatStore
    let grouped: Bool
    var thread: ThreadSummary? = nil
    var replyParent: MMPost? = nil
    var threadOpen = false
    var openThread: (() -> Void)? = nil
    @Environment(\.postActions) private var actions
    private var saved: Bool { actions?.savedIDs.contains(post.id) == true }
    private func perform(_ action: PostAction) { actions?.perform(action, post) }
    @Environment(EmojiStore.self) private var emoji: EmojiStore?
    @State private var hovered = false
    @State private var hasHovered = false
    @State private var emojiPicker = false
    private var controls: MessageControls {
        MessageControls(post: post, channel: channel, store: store, grouped: grouped, openThread: openThread)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !grouped, !post.rootID.isEmpty, let openThread {
                Button(action: openThread) {
                    Label {
                        Text(verbatim: replyParent?.message.split(whereSeparator: \.isNewline).first.map(String.init)
                             ?? replyParent?.files.first?.name ?? "Open thread")
                            .lineLimit(1)
                    } icon: { Image(systemName: "arrowshape.turn.up.left") }
                }
                .font(.caption).foregroundStyle(.secondary).buttonStyle(.plain).help("Open thread")
            }
            if !grouped {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: author).fontWeight(.semibold).authorLink(post.userID)
                    CustomStatusBadge(person: store.users[post.userID] ?? store.inbox.authors[post.userID])
                    Text(post.createdAt, style: .time).font(.caption).foregroundStyle(.secondary)
                    if post.isPinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary).accessibilityLabel("Pinned") }
                    if saved { Image(systemName: "bookmark.fill").font(.caption).foregroundStyle(Color.accentColor).accessibilityLabel("Saved") }
                }
            }
            if !post.message.isEmpty { ChannelMarkdown(text: post.message) }
            if post.editedAt != nil { Text("Edited").font(.caption2).foregroundStyle(.tertiary) }
            if !post.files.isEmpty || !post.fileIDs.isEmpty {
                TranscriptAccessory(active: actions?.active ?? true) {
                    PostAttachments(post: post, context: context, store: store.attachments)
                }
            }
            if !post.reactions.isEmpty {
                ViewThatFits {
                    HStack(spacing: 4) { reactionButtons }
                    ScrollView(.horizontal) { HStack(spacing: 4) { reactionButtons } }.scrollIndicators(.hidden)
                }
            }
            if let thread, let openThread { ThreadChip(summary: thread, store: store, open: openThread) }
        }
        .modifier(MessageRowLayout(grouped: grouped, author: author, userID: post.userID))
        .background(threadOpen ? AnyShapeStyle(Color.accentColor.opacity(0.08)) : AnyShapeStyle(.primary.opacity(hovered ? 0.035 : 0)),
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .topTrailing) {
            // Keep the menu anchor mounted when the pointer leaves for a menu.
            if hasHovered || emojiPicker {
                controls.bar(hovered: $hovered, emojiPicker: $emojiPicker)
            }
        }
        .contentShape(Rectangle())
        .onTranscriptHover(duringScroll: false) { inside in
            hovered = inside
            if inside { hasHovered = true }
        }
        .contextMenu { controls.menu { emojiPicker = true } }
        #if MFLOW_TRANSCRIPT_BENCHMARK
        .overlay(alignment: .trailing) {
            if post.id == context.last?.id {
                Color(nsColor: channel.isDM ? .magenta : .cyan).frame(width: 20, height: 12)
            }
        }
        #endif
    }
    private var author: String { store.users[post.userID]?.displayName ?? (post.userID.isEmpty ? "System" : "Member " + String(post.userID.prefix(6))) }
    @ViewBuilder private var reactionButtons: some View {
        let groups = Dictionary(grouping: post.reactions, by: \.emojiName)
        ForEach(groups.keys.sorted(), id: \.self) { name in
            let reactions = groups[name] ?? []
            let selected = reactions.contains { $0.userID == store.user?.id }
            let names = reactions.map { reaction in
                (store.users[reaction.userID] ?? store.inbox.authors[reaction.userID])?.displayName
                    ?? "Member " + String(reaction.userID.prefix(6))
            }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            Button { perform(.react(name, add: !selected)) } label: {
                HStack(spacing: 3) {
                    if let symbol = EmojiSearch.unicode(for: name) { Text(verbatim: symbol) }
                    else if let artwork = emoji?.artwork(named: name) {
                        EmojiImage(artwork: artwork).frame(width: 14, height: 14)
                    }
                    else { Text(verbatim: ":\(name):") }
                    Text(reactions.count, format: .number)
                }.font(.caption.weight(.medium)).padding(.horizontal, 7)
                    .modifier(ReactionPillSize())
                    .accessibilityLabel(":\(name):, \(reactions.count) reactions")
            }.buttonStyle(.plain)
                .modifier(ReactionPillAppearance(selected: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint(selected ? "Remove your reaction" : "Add your reaction")
                .help(([":\(name):"] + names).joined(separator: "\n"))
        }
        AddReactionPill(post: post, userID: store.user?.id, messageHovered: hovered)
    }
}

private struct AddReactionPill: View {
    let post: MMPost
    let userID: String?
    let messageHovered: Bool
    @Environment(\.postActions) private var actions
    @State private var presented = false

    var body: some View {
        let visible = messageHovered || presented
        Button { presented = true } label: {
            Image(systemName: "plus").font(.caption.weight(.semibold))
                .opacity(0.7)
                .frame(width: 26).modifier(ReactionPillSize())
        }
        .buttonStyle(.plain).modifier(ReactionPillAppearance(selected: false))
        .accessibilityLabel("Add reaction").help("Add reaction")
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .disabled(!visible)
        .accessibilityHidden(!visible)
        .onChange(of: actions?.active) { if actions?.active == false { presented = false } }
        .popover(isPresented: $presented) {
            EmojiChooser { name in
                presented = false
                actions?.toggleReaction(name, post: post, userID: userID)
            }
        }
    }
}

private extension PostActions {
    @MainActor func toggleReaction(_ name: String, post: MMPost, userID: String?) {
        let selected = post.reactions.contains { $0.emojiName == name && $0.userID == userID }
        perform(.react(name, add: !selected), post)
    }
}

/// Reuse the same menu contents and emoji picker in a SwiftUI row and a native table cell.
@MainActor
struct MessageControls {
    let post: MMPost
    let channel: MMChannel
    let store: ChatStore
    let grouped: Bool
    let openThread: (() -> Void)?

    func bar(hovered: Binding<Bool>, emojiPicker: Binding<Bool>) -> some View {
        MessageActionBar(controls: self, hovered: hovered, emojiPicker: emojiPicker)
    }

    func menu(_ showPicker: @escaping () -> Void) -> some View {
        MessageActionMenu(controls: self, showPicker: showPicker)
    }
}

private struct ActionPill: ViewModifier {
    @State private var inside = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 5).padding(.vertical, 3)
            .background(Color.primary.opacity(inside ? 0.13 : 0), in: Capsule())
            .contentShape(Capsule())
            .onHover { inside = $0 }
    }
}

private struct ActionPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(ActionPill()).opacity(configuration.isPressed ? 0.55 : 1)
    }
}

private struct MessageActionBar: View {
    let controls: MessageControls
    @Binding var hovered: Bool
    @Binding var emojiPicker: Bool
    @Environment(\.postActions) private var actions

    private func quickReaction(_ name: String) -> some View {
        let post = controls.post
        let userID = controls.store.user?.id
        let glyph = EmojiSearch.unicode(for: name)
        // Mattermost accepts aliases such as +1 and thumbsup. Toggle the existing spelling.
        let existing = post.reactions.filter { $0.emojiName == name || (glyph != nil && EmojiSearch.unicode(for: $0.emojiName) == glyph) }
        let mine = existing.first { $0.userID == userID }
        let choice = mine?.emojiName ?? existing.first?.emojiName ?? name
        let label = mine == nil ? "React with :\(choice):" : "Remove :\(choice):"
        return Button {
            actions?.toggleReaction(choice, post: post, userID: userID)
        } label: {
            Group {
                if let glyph { Text(verbatim: glyph).font(.system(size: 13)) }
                else if let artwork = controls.store.emoji.artwork(named: name) {
                    EmojiImage(artwork: artwork)
                } else { Image(systemName: "face.dashed") }
            }.frame(width: 16, height: 16)
        }
        .accessibilityLabel(label).help(label)
        .accessibilityAddTraits(mine == nil ? [] : .isSelected)
    }

    var body: some View {
        let post = controls.post
        let saved = actions?.savedIDs.contains(post.id) == true
        HStack(spacing: 1) {
            ForEach(controls.store.reactions.quick(in: post.channelID), id: \.self) { name in
                quickReaction(name)
            }
            Button("React", systemImage: "face.smiling") { emojiPicker = true }.help("React")
            if let openThread = controls.openThread {
                Button("Reply in thread", systemImage: "arrowshape.turn.up.left", action: openThread).help("Reply in thread")
            }
            Button(saved ? "Remove from Saved" : "Save", systemImage: saved ? "bookmark.fill" : "bookmark") { actions?.perform(.save, post) }
                .help(saved ? "Remove from Saved" : "Save message")
            Menu { controls.menu { emojiPicker = true } } label: { Label("Message actions", systemImage: "ellipsis") }
                .menuStyle(.borderlessButton).fixedSize().modifier(ActionPill()).help("More actions")
        }.labelStyle(.iconOnly).buttonStyle(ActionPillButtonStyle()).padding(.horizontal, 4).padding(.vertical, controls.grouped ? 0 : 2)
            .background(.regularMaterial, in: Capsule()).overlay { Capsule().stroke(.quaternary) }
            .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
            .padding(.trailing, 8)
            .opacity(hovered || emojiPicker ? 1 : 0)
            .disabled(!hovered && !emojiPicker)
            .allowsHitTesting(hovered || emojiPicker)
            .accessibilityHidden(!hovered && !emojiPicker)
            .onChange(of: actions?.active) { _, active in
                if active == false { hovered = false; emojiPicker = false }
            }
            .popover(isPresented: $emojiPicker, arrowEdge: .bottom) { EmojiChooser { name in
                emojiPicker = false
                actions?.toggleReaction(name, post: post, userID: controls.store.user?.id)
            } }
    }
}

private struct MessageActionMenu: View {
    let controls: MessageControls
    let showPicker: () -> Void
    @Environment(\.postActions) private var actions
    @Environment(\.messageEdit) private var edit

    private func perform(_ action: PostAction) { actions?.perform(action, controls.post) }

    var body: some View {
        let post = controls.post
        let store = controls.store
        let channel = controls.channel
        let saved = actions?.savedIDs.contains(post.id) == true
        if let openThread = controls.openThread {
            Button("Reply in Thread", systemImage: "bubble.left.and.bubble.right", action: openThread)
            OpenConversationWindowButton(route: .thread(containing: post))
        }
        Button("Add Reaction", systemImage: "face.smiling", action: showPicker)
        MarkMessageUnreadButton(store: store, channel: channel, post: post)
        MarkConversationReadButton(store: store, channel: channel, thread: store.inbox.snapshot.threads[post.rootID])
        Button(saved ? "Remove from Saved" : "Save Message", systemImage: "bookmark") { perform(.save) }
        Button(post.isPinned ? "Unpin" : "Pin to Conversation", systemImage: "pin") { perform(.pin) }
        if let server = store.client?.server {
            CopyMessageLink(channel: channel, postID: post.id, server: server)
        }
        if post.userID == store.user?.id {
            Divider()
            Button("Edit Message", systemImage: "pencil") { perform(.edit) }.disabled(edit?.post != nil)
            Button("Delete Message…", systemImage: "trash", role: .destructive) { perform(.delete) }
        }
    }
}

private struct ReactionPillSize: ViewModifier {
    @ScaledMetric(relativeTo: .caption) private var height: CGFloat = 20

    func body(content: Content) -> some View {
        content.frame(height: height).contentShape(Capsule())
    }
}

private struct ReactionPillAppearance: ViewModifier {
    let selected: Bool
    @State private var hovered = false

    func body(content: Content) -> some View {
        let tint: Color = selected ? .accentColor : .secondary
        let opacity = selected ? 0.18 : 0.12
        content
            .background(tint.opacity(hovered ? opacity * 2 : opacity), in: Capsule())
            .overlay {
                if selected {
                    Capsule().strokeBorder(Color.accentColor, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Capsule())
            .onTranscriptHover(duringScroll: false) { hovered = $0 }
            .pointerStyle(hovered ? .link : .default)
    }
}

/// What the channel timeline shows of a thread: who replied, how much, and the latest line.
struct ThreadSummary: Equatable {
    let root: MMPost
    let count: Int
    let unread: Int
    let participants: [String]
    let latest: MMPost?

    /// The collapsed timeline and channel read markers use only top-level posts.
    static func roots(in posts: [MMPost]) -> [MMPost] { posts.filter { $0.rootID.isEmpty } }

    static func summaries(in posts: [MMPost], unread: (String) -> Int) -> [String: ThreadSummary] {
        let replies = Dictionary(grouping: posts.filter { !$0.rootID.isEmpty }, by: \.rootID)
        var result: [String: ThreadSummary] = [:]
        for root in posts where root.rootID.isEmpty {
            let loaded = replies[root.id] ?? []
            let unreadCount = unread(root.id)
            let count = max(root.replyCount, loaded.count, unreadCount)
            guard count > 0 else { continue }
            var people: [String] = []
            for reply in loaded.reversed() where !people.contains(reply.userID) { people.append(reply.userID) }
            result[root.id] = ThreadSummary(root: root, count: count, unread: unreadCount, participants: Array(people.prefix(3).reversed()),
                                            latest: loaded.last)
        }
        return result
    }
}

struct ThreadChip: View {
    let summary: ThreadSummary
    let store: ChatStore
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 7) {
                if !summary.participants.isEmpty {
                    HStack(spacing: -5) {
                        ForEach(summary.participants, id: \.self) { id in
                            WorkspaceAvatar(name: store.users[id]?.displayName ?? "Member", id: id, size: 18, user: id)
                                .overlay { Circle().strokeBorder(.background, lineWidth: 1.5) }
                        }
                    }
                }
                Text("^[\(summary.count) reply](inflect: true)").font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor).underline(hovered)
                if summary.unread > 0 {
                    UnreadBadge(.reply, count: summary.unread, compact: true)
                }
                if let latest = summary.latest {
                    let name = store.users[latest.userID]?.displayName.split(separator: " ").first.map(String.init) ?? "Member"
                    let line = latest.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? (latest.files.first?.name ?? "Attachment")
                    Text(verbatim: name + ":").font(.caption).foregroundStyle(.secondary).lineLimit(1).authorLink(latest.userID)
                    MessageText(source: line)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).allowsHitTesting(false)
                    Text(latest.createdAt, style: .time).font(.caption2).foregroundStyle(.secondary).layoutPriority(1)
                }
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.leading, summary.participants.isEmpty ? 10 : 5).padding(.trailing, 9).padding(.vertical, 4)
            .background(hovered ? AnyShapeStyle(Color.accentColor.opacity(0.10)) : AnyShapeStyle(.background.opacity(0.65)), in: Capsule())
            .overlay { Capsule().strokeBorder(hovered ? AnyShapeStyle(Color.accentColor.opacity(0.5)) : AnyShapeStyle(.quaternary)) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onTranscriptHover(duringScroll: false) { hovered = $0 }
        .pointerStyle(hovered ? .link : .default)
        .accessibilityLabel(Text("Open thread, ^[\(summary.count) reply](inflect: true)"))
        .accessibilityValue(summary.unread > 0 ? Text("^[\(summary.unread) unread reply](inflect: true)") : Text(""))
        .help(summary.unread > 0 ? Text("Open thread · ^[\(summary.unread) unread reply](inflect: true)") : Text("Open thread"))
    }
}

struct CopyMessageLink: View {
    let channel: MMChannel
    let postID: String
    let server: URL

    var body: some View {
        Button("Copy Link", systemImage: "link") {
            let link = channel.permalink(to: postID, on: server).absoluteString
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(link, forType: .string)
            pasteboard.setString(link, forType: .URL)
        }
    }
}

struct ChannelMarkdown: View {
    @Environment(EmojiStore.self) private var emoji: EmojiStore?
    @Environment(\.profileStore) private var store
    let text: String
    var body: some View {
        if MessageInline.isEmojiOnly(text, resolvesShortcode: { name in
            EmojiSearch.unicode(for: name) != nil || emoji?.artwork(named: name) != nil
        }) {
            MessageText(source: text, size: MessageInline.largeEmojiSize)
                .font(.system(size: MessageInline.largeEmojiSize))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } else {
            markdown
        }
    }

    @ViewBuilder private var markdown: some View {
        let blocks = Self.blocks(text)
        if blocks.count == 1, case let .paragraph(paragraph) = blocks[0] {
            inline(paragraph)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .code(let text, let language):
                        ScrollView(.horizontal) {
                            Group {
                                if let language {
                                    CodeText(text).highlightMode(.languageAliasIgnoreIllegal(language))
                                } else {
                                    Text(verbatim: text)
                                }
                            }
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                        }.background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 6))
                    case .heading(let level, let text):
                        inline(text).font(level == 1 ? .title2 : level == 2 ? .title3 : .headline).fontWeight(.semibold)
                    case .quote(let text):
                        HStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: 2).fill(.tertiary).frame(width: 3)
                            inline(text).foregroundStyle(.secondary)
                        }.fixedSize(horizontal: false, vertical: true)
                    case .rule: Divider().padding(.vertical, 3)
                    case .paragraph(let text): inline(text)
                    }
                }
            }
        }
    }
    @ViewBuilder private func inline(_ text: String) -> some View {
        let message = MessageText(source: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        if text.contains("/pl/") || text.localizedCaseInsensitiveContains(".gif") {
            VStack(alignment: .leading, spacing: 4) {
                message
                if text.contains("/pl/"), let server = store?.client?.server {
                    ForEach(MessagePermalink.ids(in: text, server: server), id: \.self) { id in
                        LinkedMessagePreview(id: id)
                    }
                }
                if text.localizedCaseInsensitiveContains(".gif") {
                    ForEach(MessageInline.gifURLs(in: text).prefix(3), id: \.self) { url in InlineGIF(url: url) }
                }
            }
        } else { message }
    }
    enum Block: Equatable { case paragraph(String), heading(Int, String), quote(String), code(String, language: String?), rule }
    static func blocks(_ text: String) -> [Block] {
        var result: [Block] = []
        var lines: [String] = []
        var quote = false
        var fence: (marker: Character, length: Int, language: String?)?
        func flush() {
            guard !lines.isEmpty else { return }
            let body = lines.joined(separator: "\n")
            if let fence {
                result.append(.code(body, language: fence.language))
            } else {
                result.append(quote ? .quote(body) : .paragraph(body))
            }
            lines.removeAll(keepingCapacity: true)
        }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let marker = trimmed.first
            if let marker, marker == "`" || marker == "~" {
                let length = trimmed.prefix(while: { $0 == marker }).count
                let info = trimmed.dropFirst(length)
                if let open = fence {
                    if marker == open.marker, length >= open.length, info.isEmpty {
                        flush()
                        fence = nil
                        continue
                    }
                } else if length >= 3 {
                    flush()
                    let language = info.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).first?.lowercased()
                    fence = (marker, length, language)
                    quote = false
                    continue
                }
            }
            if fence != nil { lines.append(line); continue }
            if trimmed.isEmpty { flush(); quote = false; continue }
            let isQuote = trimmed.hasPrefix(">")
            if isQuote != quote { flush(); quote = isQuote }
            if isQuote {
                lines.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                continue
            }
            let level = trimmed.prefix(while: { $0 == "#" }).count
            if (1...6).contains(level), trimmed.dropFirst(level).first == " " {
                flush()
                result.append(.heading(level, String(trimmed.dropFirst(level + 1))))
            } else if trimmed.count >= 3, Set(trimmed).count == 1, marker == "-" || marker == "*" || marker == "_" {
                flush(); result.append(.rule)
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                let indent = line.prefix(while: { $0.isWhitespace })
                lines.append(indent + "•  " + trimmed.dropFirst(2))
            } else { lines.append(line) }
        }
        flush()
        return result
    }
}
