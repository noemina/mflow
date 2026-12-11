import AppKit
import MFlowCore
import SwiftUI

/// Tracks the last 85 points of the transcript without observing every scroll offset.
struct ConversationBottomProximity: View {
    let changed: (Bool) -> Void

    var body: some View {
        Color.clear.frame(height: 85).allowsHitTesting(false).accessibilityHidden(true)
            .onScrollVisibilityChange(threshold: 0.01, changed)
    }
}

struct UnreadMessagesDivider: View {
    static func firstUnread(in posts: [MMPost], after boundary: Date?, excluding rootID: String? = nil) -> MMPost? {
        guard let boundary, boundary.timeIntervalSince1970 > 0 else { return nil }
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
                Text(verbatim: store.users[post.userID]?.displayName ?? "Member").fontWeight(.semibold)
                Text(post.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            Group {
                if post.message.isEmpty { Text(verbatim: post.files.first?.name ?? "Attachment") }
                else { MessageText(source: post.message) }
            }.lineLimit(3).multilineTextAlignment(.leading)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
    }
}

struct ChannelMessageRow: View {
    let post: MMPost
    let channel: MMChannel
    let context: [MMPost]
    let store: ChatStore
    let grouped: Bool
    let saved: Bool
    var thread: ThreadSummary? = nil
    var threadOpen = false
    var openThread: () -> Void
    var react: (String, Bool) -> Void
    var save: () -> Void
    var pin: () -> Void
    var edit: () -> Void
    var delete: () -> Void
    @Environment(EmojiStore.self) private var emoji: EmojiStore?
    @State private var hovered = false
    @State private var hasHovered = false
    @State private var emojiPicker = false

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            if grouped { Color.clear.frame(width: 30, height: 1) }
            else {
                WorkspaceAvatar(name: author, id: post.userID, size: 30, user: post.userID)
            }
            VStack(alignment: .leading, spacing: 4) {
                if !grouped {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: author).fontWeight(.semibold)
                        Text(post.createdAt, style: .time).font(.caption).foregroundStyle(.secondary)
                        if post.isPinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary).accessibilityLabel("Pinned") }
                        if saved { Image(systemName: "bookmark.fill").font(.caption).foregroundStyle(Color.accentColor).accessibilityLabel("Saved") }
                    }
                }
                if !post.message.isEmpty { ChannelMarkdown(text: post.message) }
                if post.editedAt != nil { Text("Edited").font(.caption2).foregroundStyle(.tertiary) }
                if !post.files.isEmpty || !post.fileIDs.isEmpty { PostAttachments(post: post, context: context, store: store.attachments) }
                if !post.reactions.isEmpty {
                    ViewThatFits {
                        HStack(spacing: 4) { reactionButtons }
                        ScrollView(.horizontal) { HStack(spacing: 4) { reactionButtons } }.scrollIndicators(.hidden)
                    }
                }
                if let thread { ThreadChip(summary: thread, store: store, open: openThread) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, grouped ? 3 : 7).padding(.horizontal, 10)
        .background(threadOpen ? AnyShapeStyle(Color.accentColor.opacity(0.08)) : AnyShapeStyle(.primary.opacity(hovered ? 0.035 : 0)),
                    in: RoundedRectangle(cornerRadius: 12))
        .frame(minHeight: 28)
        .overlay(alignment: .topTrailing) {
            if hasHovered || emojiPicker { actionBar }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            hovered = inside
            if inside { hasHovered = true }
        }
        .contextMenu { messageActions }
    }
    // Mount the controls on first use. Keeping the anchor alive lets its menu outlive a hover.
    private var actionBar: some View {
        HStack(spacing: 6) {
            Button("React", systemImage: "face.smiling") { emojiPicker = true }.help("React")
            Button("Reply in thread", systemImage: "arrowshape.turn.up.left", action: openThread).help("Reply in thread")
            Button(saved ? "Remove from Saved" : "Save", systemImage: saved ? "bookmark.fill" : "bookmark", action: save)
                .help(saved ? "Remove from Saved" : "Save message")
            Menu { messageActions } label: { Label("Message actions", systemImage: "ellipsis") }
                .menuStyle(.borderlessButton).fixedSize().help("More actions")
        }.labelStyle(.iconOnly).buttonStyle(.borderless).padding(.horizontal, 9).padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule()).overlay { Capsule().stroke(.quaternary) }
            .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
            .padding(.trailing, 8)
            .opacity(hovered || emojiPicker ? 1 : 0)
            .disabled(!hovered && !emojiPicker)
            .allowsHitTesting(hovered || emojiPicker)
            .accessibilityHidden(!hovered && !emojiPicker)
            .popover(isPresented: $emojiPicker, arrowEdge: .bottom) { EmojiChooser { name in
                emojiPicker = false
                let selected = post.reactions.contains { $0.emojiName == name && $0.userID == store.user?.id }
                react(name, !selected)
            } }
    }

    private var author: String { store.users[post.userID]?.displayName ?? (post.userID.isEmpty ? "System" : "Member " + String(post.userID.prefix(6))) }
    @ViewBuilder private var reactionButtons: some View {
        let groups = Dictionary(grouping: post.reactions, by: \.emojiName)
        ForEach(groups.keys.sorted(), id: \.self) { name in
            let reactions = groups[name] ?? []
            let selected = reactions.contains { $0.userID == store.user?.id }
            Button { react(name, !selected) } label: {
                HStack(spacing: 3) {
                    if let symbol = EmojiChooser.unicode(for: name) { Text(verbatim: symbol) }
                    else if let artwork = emoji?.artwork(named: name) {
                        EmojiImage(artwork: artwork).frame(width: 14, height: 14)
                    }
                    else { Text(verbatim: ":\(name):") }
                    Text(reactions.count, format: .number)
                }.font(.caption.weight(.medium)).padding(.horizontal, 7).padding(.vertical, 3)
                    .accessibilityLabel(":\(name):, \(reactions.count) reactions")
            }.buttonStyle(.plain).background(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12), in: Capsule())
                .help(":\(name): · " + reactions.map { store.users[$0.userID]?.displayName ?? "Member" }.joined(separator: ", "))
        }
    }
    @ViewBuilder private var messageActions: some View {
        Button("Reply in Thread", systemImage: "bubble.left.and.bubble.right", action: openThread)
        OpenConversationWindowButton(route: .thread(containing: post))
        Button("Add Reaction", systemImage: "face.smiling") { emojiPicker = true }
        MarkMessageUnreadButton(store: store, channel: channel, post: post)
        Button(saved ? "Remove from Saved" : "Save Message", systemImage: "bookmark", action: save)
        Button(post.isPinned ? "Unpin" : "Pin to Conversation", systemImage: "pin", action: pin)
        CopyMessageLink(channel: channel, postID: post.id)
        if post.userID == store.user?.id {
            Divider()
            Button("Edit Message…", systemImage: "pencil", action: edit)
            Button("Delete Message…", systemImage: "trash", role: .destructive, action: delete)
        }
    }
}

/// What the channel timeline shows of a thread: who replied, how much, and the latest line.
struct ThreadSummary: Equatable {
    let count: Int
    let unread: Int
    let participants: [String]
    let latest: MMPost?

    /// Replies stay out of the timeline, so a row is drawn only for posts that start a conversation.
    static func roots(in posts: [MMPost]) -> [MMPost] { posts.filter { $0.rootID.isEmpty } }

    static func summaries(in posts: [MMPost], unread: (String) -> Int) -> [String: ThreadSummary] {
        let replies = Dictionary(grouping: posts.filter { !$0.rootID.isEmpty }, by: \.rootID)
        var result: [String: ThreadSummary] = [:]
        for root in posts where root.rootID.isEmpty {
            let loaded = replies[root.id] ?? []
            let count = max(root.replyCount, loaded.count)
            guard count > 0 else { continue }
            var people: [String] = []
            for reply in loaded.reversed() where !people.contains(reply.userID) { people.append(reply.userID) }
            result[root.id] = ThreadSummary(count: count, unread: unread(root.id), participants: Array(people.prefix(3).reversed()),
                                            latest: loaded.last)
        }
        return result
    }
}

struct ThreadChip: View {
    let summary: ThreadSummary
    let store: ChatStore
    let open: () -> Void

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
                Text("^[\(summary.count) reply](inflect: true)").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                if summary.unread > 0 {
                    Text("\(summary.unread) new").font(.caption2.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1).background(Color.accentColor, in: Capsule())
                }
                if let latest = summary.latest {
                    let name = store.users[latest.userID]?.displayName.split(separator: " ").first.map(String.init) ?? "Member"
                    let line = latest.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? (latest.files.first?.name ?? "Attachment")
                    MessageText(source: line, prefix: name + ": ").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text(latest.createdAt, style: .time).font(.caption2).foregroundStyle(.secondary).layoutPriority(1)
                }
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.leading, summary.participants.isEmpty ? 10 : 5).padding(.trailing, 9).padding(.vertical, 4)
            .background(.background.opacity(0.65), in: Capsule())
            .overlay { Capsule().strokeBorder(.quaternary) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Open thread, ^[\(summary.count) reply](inflect: true)"))
        .help("Open thread")
    }
}

struct CopyMessageLink: View {
    let channel: MMChannel
    let postID: String

    var body: some View {
        Button("Copy Link", systemImage: "link") {
            let link = channel.permalink(to: postID, on: DesktopLogin.server).absoluteString
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(link, forType: .string)
            pasteboard.setString(link, forType: .URL)
        }
    }
}

struct ChannelMarkdown: View {
    let text: String
    var body: some View {
        let blocks = Self.blocks(text)
        if blocks.count == 1, case let .paragraph(paragraph) = blocks[0] {
            inline(paragraph)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .code(let text):
                        ScrollView(.horizontal) {
                            Text(verbatim: text).font(.system(.body, design: .monospaced)).textSelection(.enabled).padding(8)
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
    private func inline(_ text: String) -> some View {
        MessageText(source: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
    enum Block: Equatable { case paragraph(String), heading(Int, String), quote(String), code(String), rule }
    static func blocks(_ text: String) -> [Block] {
        var result: [Block] = []
        var lines: [String] = []
        var quote = false
        var fence: Character?
        func flush() {
            guard !lines.isEmpty else { return }
            let body = lines.joined(separator: "\n")
            result.append(fence != nil ? .code(body) : quote ? .quote(body) : .paragraph(body))
            lines.removeAll(keepingCapacity: true)
        }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let marker = trimmed.first
            if let marker, (marker == "\u{60}" || marker == "~"),
               trimmed.prefix(while: { $0 == marker }).count >= 3, fence == nil || fence == marker {
                flush()
                fence = fence == nil ? marker : nil
                quote = false
                continue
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
