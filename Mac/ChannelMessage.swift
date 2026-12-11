import AppKit
import MFlowCore
import SwiftUI

struct CompactPost: View {
    let post: MMPost
    let store: ChatStore

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: store.users[post.userID]?.displayName ?? "Member").fontWeight(.semibold)
                Text(post.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim: post.message.isEmpty ? (post.files.first?.name ?? "Attachment") : post.message)
                .lineLimit(3).multilineTextAlignment(.leading)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
    }
}

struct ChannelMessageRow: View {
    let post: MMPost
    let context: [MMPost]
    let store: ChatStore
    let grouped: Bool
    let saved: Bool
    var openThread: () -> Void
    var react: (String, Bool) -> Void
    var save: () -> Void
    var pin: () -> Void
    var edit: () -> Void
    var delete: () -> Void
    @State private var hovered = false
    @State private var emojiPicker = false

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            if grouped { Color.clear.frame(width: 30, height: 1) }
            else {
                WorkspaceAvatar(name: author, id: post.userID, size: 30)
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
                if post.replyCount > 0 || !post.rootID.isEmpty {
                    Button { openThread() } label: {
                        Label(post.replyCount > 0 ? "\(post.replyCount) \(post.replyCount == 1 ? "reply" : "replies")" : "View thread", systemImage: "bubble.left.and.bubble.right")
                            .font(.caption.weight(.semibold)).padding(.horizontal, 7).padding(.vertical, 3)
                    }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
                        .background(Color.accentColor.opacity(0.09), in: Capsule())
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, grouped ? 3 : 8)
        .contentShape(Rectangle()).onHover { hovered = $0 }
        .overlay(alignment: .topTrailing) {
            if hovered || emojiPicker {
                HStack(spacing: 6) {
                    Button("React", systemImage: "face.smiling") { emojiPicker = true }.help("React")
                    Button("Reply in thread", systemImage: "bubble.left.and.bubble.right", action: openThread).help("Reply in thread")
                    Menu { messageActions } label: { Label("Message actions", systemImage: "ellipsis") }
                        .menuStyle(.borderlessButton).fixedSize().help("More actions")
                }.labelStyle(.iconOnly).buttonStyle(.borderless).padding(.horizontal, 8).padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule()).overlay { Capsule().stroke(.quaternary) }
                    .popover(isPresented: $emojiPicker, arrowEdge: .bottom) { EmojiChooser { name in
                        emojiPicker = false
                        let selected = post.reactions.contains { $0.emojiName == name && $0.userID == store.user?.id }
                        react(name, !selected)
                    } }
            }
        }
        .contextMenu { messageActions }
    }
    private var author: String { store.users[post.userID]?.displayName ?? (post.userID.isEmpty ? "System" : "Member " + String(post.userID.prefix(6))) }
    @ViewBuilder private var reactionButtons: some View {
        let groups = Dictionary(grouping: post.reactions, by: \.emojiName)
        ForEach(groups.keys.sorted(), id: \.self) { name in
            let reactions = groups[name] ?? []
            let selected = reactions.contains { $0.userID == store.user?.id }
            Button { react(name, !selected) } label: {
                Text("\(EmojiChooser.symbol(for: name)) \(reactions.count)").font(.caption.weight(.medium)).padding(.horizontal, 7).padding(.vertical, 3)
            }.buttonStyle(.plain).background(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12), in: Capsule())
                .help(":\(name): · " + reactions.map { store.users[$0.userID]?.displayName ?? "Member" }.joined(separator: ", "))
        }
    }
    @ViewBuilder private var messageActions: some View {
        Button("Reply in Thread", systemImage: "bubble.left.and.bubble.right", action: openThread)
        OpenConversationWindowButton(route: .thread(containing: post))
        Button("Add Reaction", systemImage: "face.smiling") { hovered = true; emojiPicker = true }
        Button(saved ? "Remove from Saved" : "Save Message", systemImage: "bookmark", action: save)
        Button(post.isPinned ? "Unpin" : "Pin to Conversation", systemImage: "pin", action: pin)
        Button("Copy Link", systemImage: "link") {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents(); pasteboard.setString("mflow://message/\(post.channelID)/\(post.id)", forType: .string)
        }
        if post.userID == store.user?.id {
            Divider()
            Button("Edit Message…", systemImage: "pencil", action: edit)
            Button("Delete Message…", systemImage: "trash", role: .destructive, action: delete)
        }
    }
}

struct ChannelMarkdown: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(Self.blocks(text).enumerated()), id: \.offset) { _, block in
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
    private func inline(_ text: String) -> some View {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var formatted = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        let visible = String(formatted.characters)
        let matches = Self.links?.matches(in: visible, range: NSRange(visible.startIndex..., in: visible)) ?? []
        for match in matches {
            guard let url = match.url, ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? ""),
                  let str = Range(match.range, in: visible), let range = Range(str, in: formatted), formatted[range].link == nil
            else { continue }
            formatted[range].link = url
        }
        return Text(formatted).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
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

private struct EmojiChooser: View {
    let select: (String) -> Void
    @State private var name = ""
    static let common = [("thumbsup", "👍"), ("heart", "❤️"), ("eyes", "👀"), ("tada", "🎉"), ("rocket", "🚀"),
                         ("white_check_mark", "✅"), ("thinking", "🤔"), ("wave", "👋"), ("laughing", "😆"), ("clap", "👏"),
                         ("fire", "🔥"), ("pray", "🙏"), ("star", "⭐"), ("smile", "😄"), ("thumbsdown", "👎")]
    static func symbol(for name: String) -> String {
        if name == "+1" { return "👍" }
        if name == "-1" { return "👎" }
        return common.first { $0.0 == name }?.1 ?? ":\(name):"
    }
    var body: some View {
        VStack(alignment: .leading) {
            TextField("Emoji name", text: $name).onSubmit {
                let trimmed = name.trimmingCharacters(in: CharacterSet(charactersIn: ": "))
                if !trimmed.isEmpty { select(trimmed) }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5)) {
                ForEach(Self.common.filter { name.isEmpty || $0.0.localizedCaseInsensitiveContains(name) }, id: \.0) { item in
                    Button(item.1) { select(item.0) }.buttonStyle(.borderless).font(.title2).help(item.0)
                }
            }
        }.padding(12).frame(width: 216)
    }
}
