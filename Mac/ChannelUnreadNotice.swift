import MFlowCore
import SwiftUI

/// A direct jump for unread activity outside the loaded transcript.
struct ChannelUnreadNotice: View {
    let store: ChatStore
    let request: ChannelUnreadRequest
    let rows: UnreadActivityRows
    let post: MMPost
    let route: JumpRoute
    let open: (JumpRoute) -> Void
    let dismiss: () -> Void
    @State private var showingAll = false

    private var label: (LocalizedStringKey, UnreadBadge.Kind) {
        if case let .thread(_, _, replyID) = route { return (replyID == nil ? "Unread thread" : "Unread reply", .reply) }
        return ("Unread message", .message)
    }

    var body: some View {
        let (heading, kind) = label
        let author = (store.users[post.userID] ?? request.snapshot.authors[post.userID])?.displayName
        let line = post.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? post.files.first?.name ?? String(localized: "Attachment")
        let prefix = author.map { $0 + " · " } ?? ""
        HStack(spacing: 10) {
            Button { open(route) } label: {
                HStack(spacing: 7) {
                    Label(heading, systemImage: kind.symbol)
                        .font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor).fixedSize()
                    if let author { Text(verbatim: author).lineLimit(1).authorLink(post.userID) }
                    MessageText(source: line)
                        .lineLimit(1).truncationMode(.tail).allowsHitTesting(false)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).pointerStyle(.link)
            .accessibilityLabel(Text("\(Text(heading)). \(prefix)\(line)"))
            .accessibilityIdentifier("channel-unread-jump")

            if rows.messages.count + rows.threads.count > 1 || rows.unlocatedCount > 0 {
                Button("Show all") { showingAll = true }
                    .buttonStyle(.link).fixedSize()
                    .popover(isPresented: $showingAll) {
                        ChannelUnreadActivity(store: store, request: request, rows: rows) { target in
                            showingAll = false
                            open(target)
                        }
                    }
            }
            Button("Dismiss unread summary", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Dismiss unread summary")
        }
        .padding(.horizontal, 14).padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.08))
        .overlay(alignment: .bottom) { Divider() }
    }
}
