import AppKit
import MFlowCore
import SwiftUI

extension ChatStore {
    func profile(for reference: MessageReference) async throws -> MMUser? {
        switch reference {
        case .author(let id):
            if let known = users[id] ?? inbox.authors[id] ?? (user?.id == id ? user : nil) { return known }
            return try await client?.users(ids: [id])[id]
        case .person(let name):
            let matches: (MMUser) -> Bool = { $0.username.caseInsensitiveCompare(name) == .orderedSame }
            if let known = users.values.first(where: matches) ?? inbox.authors.values.first(where: matches) { return known }
            return try await client?.user(named: name)
        case .channel: return nil
        }
    }
}

extension MMCustomStatus {
    var symbol: String {
        if emoji.isEmpty { return "💬" }
        if emoji.count == 1 { return emoji }
        return EmojiSearch.unicode(for: emoji) ?? ":\(emoji):"
    }
    var summary: String { text.isEmpty ? symbol : symbol + " " + text }
}

extension View {
    // Direct messages have separate hover targets for the profile and status.
    @ViewBuilder func conversationHelp(_ text: Text, partner: String?) -> some View {
        if partner == nil { self.help(text) } else { self }
    }
}

struct CustomStatusBadge: View {
    let person: MMUser?
    @Environment(EmojiStore.self) private var emoji: EmojiStore?

    var body: some View {
        if let status = person?.customStatus {
            Group {
                if status.symbol.hasPrefix(":"), let artwork = emoji?.artwork(named: status.emoji) {
                    EmojiImage(artwork: artwork).frame(width: 15, height: 15)
                } else {
                    Text(verbatim: status.symbol).lineLimit(1).font(.callout)
                }
            }
            .help(status.summary).accessibilityLabel(status.summary)
        }
    }
}

private struct ProfileCard: View {
    let person: MMUser

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                WorkspaceAvatar(name: person.displayName, id: person.id, size: 48, user: person.id)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: person.displayName).font(.headline)
                    Text(verbatim: "@" + person.username).foregroundStyle(.secondary)
                }
            }
            if let status = person.customStatus { Text(verbatim: status.summary) }
            if person.isBot == true { Label("Bot", systemImage: "cpu") }
            else if person.roles?.contains("system_admin") == true { Label("System admin", systemImage: "person.badge.key") }
            else if person.roles?.contains("system_guest") == true { Label("Guest", systemImage: "person") }
            if let nickname = person.nickname, !nickname.isEmpty, nickname != person.displayName {
                Label(nickname, systemImage: "person.text.rectangle")
            }
            if let position = person.position, !position.isEmpty { Label(position, systemImage: "briefcase") }
            if let email = person.email, !email.isEmpty { Label(email, systemImage: "envelope") }
            if let zone = person.localTimeZone {
                Divider()
                TimelineView(.everyMinute) { context in
                    Label {
                        Text(context.date, format: .dateTime.weekday().hour().minute().timeZone(.specificName(.short)))
                            .environment(\.timeZone, zone)
                    } icon: { Image(systemName: "clock") }
                }
                Text(verbatim: zone.identifier.replacingOccurrences(of: "_", with: " "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout).padding(16).frame(width: 288, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: .rect(cornerRadius: 14))
    }
}

/// A non-interactive child panel keeps the pointer and first click on the name,
/// including when the name sits inside a row with its own click action.
@MainActor
final class ProfileHover {
    private var task: Task<Void, Never>?
    private var panel: NSPanel?

    func dismiss() {
        task?.cancel()
        task = nil
        if let panel { panel.parent?.removeChildWindow(panel) }
        panel?.orderOut(nil)
        panel = nil
    }

    func show(_ reference: MessageReference, store: ChatStore, anchor: NSView, rect: CGRect) {
        task = Task { [weak self, weak anchor] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let client = store.client,
                  let cached = try? await store.profile(for: reference), !Task.isCancelled else { return }
            let person = await store.refreshedProfile(cached)
            guard !Task.isCancelled, store.client === client, let self, let anchor,
                  let window = anchor.window, let screen = window.screen else { return }
            let view = NSHostingView(rootView: ProfileCard(person: person).environment(store.avatars))
            let size = view.fittingSize
            let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
            let name = window.convertToScreen(anchor.convert(rect, to: nil))
            let x = min(max(bounds.minX, name.minX), bounds.maxX - size.width)
            let below = name.minY - size.height - 6
            let y = below < bounds.minY ? name.maxY + 6 : below
            let panel = NSPanel(contentRect: NSRect(origin: CGPoint(x: x, y: y), size: size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = true
            panel.ignoresMouseEvents = true
            panel.contentView = view
            window.addChildWindow(panel, ordered: .above)
            self.panel = panel
        }
    }
}
