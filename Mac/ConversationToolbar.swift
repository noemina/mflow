import MFlowCore
import SwiftUI

struct ConversationPanels {
    var pinnedChannel: String?
    var searchedChannel: String?
}

extension EnvironmentValues {
    @Entry var conversationPanels: Binding<ConversationPanels> = .constant(ConversationPanels())
}

/// Each window owns one toolbar across navigation and transcript loads. A conversation
/// opened beside it keeps its controls in its own pane.
struct ConversationToolbar: ViewModifier {
    let store: ChatStore
    let route: JumpRoute
    @Binding var thread: String?
    var embedded = false
    let offersNewWindow: Bool
    let showFiles: (String) -> Void
    @State private var panels = ConversationPanels()

    private var channel: MMChannel? {
        switch route {
        case let .channel(id), let .message(id, _), let .file(id, _, _): store.channel(withID: id)
        default: nil
        }
    }

    func body(content: Content) -> some View {
        let body = content.environment(\.conversationPanels, $panels)
        Group {
            if embedded {
                body.safeAreaInset(edge: .top, spacing: 0) {
                    if let channel {
                        HStack(spacing: 12) {
                            Spacer()
                            if !channel.isDM { follow(channel) }
                            search(channel)
                            pins(channel)
                            files(channel)
                            readStatus(channel)
                            OpenConversationWindowButton(route: .channel(channel.id))
                        }
                        .buttonStyle(.borderless).labelStyle(.iconOnly).padding(.horizontal, 12).padding(.vertical, 6)
                    } else if route == .inbox {
                        markInboxRead.frame(maxWidth: .infinity, alignment: .trailing).padding(6)
                    }
                }
            } else {
                body.toolbar {
                    if let channel {
                        if !channel.isDM {
                            ToolbarItem(id: "conversation.follow") { follow(channel) }
                        }
                        ToolbarItem(id: "conversation.search") { search(channel) }
                        ToolbarItem(id: "conversation.pins") { pins(channel) }
                        ToolbarItem(id: "conversation.files") { files(channel) }
                        ToolbarItem(id: "conversation.read") { readStatus(channel) }
                        if offersNewWindow {
                            ToolbarItem(id: "conversation.open") {
                                OpenConversationWindowButton(route: .channel(channel.id)).labelStyle(.iconOnly)
                            }
                        }
                    } else if route == .inbox {
                        ToolbarItem(id: "inbox.read") { markInboxRead }
                    }
                }
            }
        }
        .onChange(of: channel?.id) { _, _ in panels = ConversationPanels() }
    }

    private func follow(_ channel: MMChannel) -> some View {
        FollowLevelPicker(store: store.inbox, channel: channel).id(channel.id).labelStyle(.iconOnly)
    }

    private func search(_ channel: MMChannel) -> some View {
        Button("Search", systemImage: "magnifyingglass") {
            panels.searchedChannel = panels.searchedChannel == channel.id ? nil : channel.id
        }.keyboardShortcut("f").help("Search in conversation")
    }

    private func pins(_ channel: MMChannel) -> some View {
        let showing = panels.pinnedChannel == channel.id
        return Button("Pinned Messages", systemImage: showing ? "pin.fill" : "pin") {
            thread = nil
            panels.pinnedChannel = showing ? nil : channel.id
        }.help("Pinned messages")
    }

    private func files(_ channel: MMChannel) -> some View {
        Button("Files", systemImage: "paperclip") { showFiles(channel.id) }.help("Files in this conversation")
    }

    private func readStatus(_ channel: MMChannel) -> some View {
        Menu("Read Status", systemImage: "envelope") {
            MarkMessageUnreadButton(store: store, channel: channel)
            Button("Mark Conversation as Read", systemImage: "envelope.open") {
                Task { await store.inbox.markRead(channel: channel, through: channel.lastPostAt) }
            }.disabled(store.isOffline)
        }.help("Change conversation read status")
    }

    private var markInboxRead: some View {
        Button("Mark Inbox as Read", systemImage: "checkmark.circle") { Task { await store.inbox.markAllRead() } }
            .keyboardShortcut("a", modifiers: [.shift, .command]).disabled(store.inbox.items.isEmpty)
            .help("Mark everything in the Inbox as read (⇧⌘A)")
    }
}
