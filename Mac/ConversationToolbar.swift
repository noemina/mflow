import MFlowCore
import SwiftUI

struct ConversationPanels {
    var pinnedChannel: String?
    var searchedChannel: String?
}

extension EnvironmentValues {
    @Entry var embeddedConversation = false
    @Entry var conversationPanels: Binding<ConversationPanels> = .constant(ConversationPanels())
}

/// Keep the hover target inside the button so the whole highlight can be clicked.
struct ConversationHoverIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label(configuration).labelStyle(.iconOnly)
            .modifier(ConversationControlHover())
    }
}

struct ConversationControlHover: ViewModifier {
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content
            .frame(minWidth: 28, minHeight: 26)
            .contentShape(Rectangle())
            .overlay { ConversationHoverOverlay(enabled: enabled).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

/// Native toolbar hosts route pointer tracking differently from the SwiftUI window content.
/// This decoration follows the full control bounds, including a menu's disclosure arrow.
private struct ConversationHoverOverlay: NSViewRepresentable {
    let enabled: Bool

    func makeNSView(context: Context) -> ConversationHoverSurface { ConversationHoverSurface() }
    func updateNSView(_ view: ConversationHoverSurface, context: Context) { view.enabled = enabled }
}

final class ConversationHoverSurface: WindowPointerRegionView {
    var enabled = true { didSet { if enabled != oldValue { needsDisplay = true } } }
    private(set) var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }

    override func windowPointerMoved(to point: NSPoint?) {
        hovered = point.map { bounds.intersection(visibleRect).contains(convert($0, from: nil)) } ?? false
    }

    override func draw(_ dirtyRect: NSRect) {
        guard enabled, hovered else { return }
        NSColor.labelColor.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }
}

struct ExpandThreadsToggle: View {
    @Bindable var inbox: InboxStore
    let channelID: String

    var body: some View {
        let expanded = inbox.settings[expandThreads: channelID]
        Toggle("Expand All Threads", systemImage: expanded ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right",
               isOn: $inbox.settings[expandThreads: channelID])
            .help(expanded ? "Collapse all threads" : "Expand all threads")
    }
}

/// Each window owns one toolbar across navigation and transcript loads. A conversation
/// opened beside it keeps its controls in its own pane.
struct ConversationToolbar: ViewModifier {
    let store: ChatStore
    let route: JumpRoute
    @Binding var thread: String?
    var embedded = false
    var sidebarTeam: String?
    let offersNewWindow: Bool
    let showFiles: (String) -> Void
    let open: (JumpRoute) -> Void
    @State private var panels = ConversationPanels()
    @State private var activity: ChannelUnreadRequest?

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
                body.environment(\.embeddedConversation, true).safeAreaInset(edge: .top, spacing: 0) {
                    if channel != nil || route == .inbox {
                        embeddedActions.frame(maxWidth: .infinity, alignment: .trailing)
                            .padding(.horizontal, 8).padding(.vertical, 5).background(.bar)
                    }
                }
            } else {
                body.toolbar {
                    if let channel {
                        // A SwiftUI Window moves ToolbarSpacer ahead of the sidebar when the DM
                        // heading replaces the title. Keep the space with the conversation actions.
                        ToolbarItem { Spacer() }
                        ToolbarItem(id: "conversation.favorite") { favorite(channel) }
                        // Adding or removing an item makes AppKit lay out the entire toolbar.
                        // DMs are always included, so show their fixed setting in the same slot.
                        ToolbarItem(id: "conversation.inbox") { inbox(channel).disabled(channel.isDM) }
                        ToolbarItem(id: "conversation.notifications") { alerts(channel) }
                        ToolbarItem(id: "conversation.expandThreads") { expandThreads(channel) }
                        ToolbarItem(id: "conversation.search") { search(channel) }
                        ToolbarItem(id: "conversation.pins") { pins(channel) }
                        ToolbarItem(id: "conversation.files") { files(channel) }
                        ToolbarItem(id: "conversation.read") { readStatus(channel) }
                        if offersNewWindow {
                            ToolbarItem(id: "conversation.open") {
                                OpenConversationWindowButton(route: .channel(channel.id)).labelStyle(.iconOnly)
                                    .modifier(ConversationControlHover())
                            }
                        }
                    } else if route == .inbox {
                        ToolbarItem(id: "inbox.read") { markInboxRead }
                    }
                }
                .transaction(value: channel?.id) { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
                .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
            }
        }
        .onChange(of: channel?.id) { _, _ in
            if panels.pinnedChannel != nil || panels.searchedChannel != nil { panels = ConversationPanels() }
            if activity != nil { activity = nil }
        }
    }

    private var embeddedActions: some View {
        HStack(spacing: 3) {
            if let channel {
                favorite(channel)
                inbox(channel).disabled(channel.isDM)
                alerts(channel)
                expandThreads(channel).labelsHidden()
                search(channel)
                pins(channel)
                files(channel)
                readStatus(channel)
                if offersNewWindow {
                    OpenConversationWindowButton(route: .channel(channel.id)).modifier(ConversationControlHover())
                }
            } else if route == .inbox {
                markInboxRead
            }
        }
        .buttonStyle(.borderless).menuStyle(.borderlessButton)
        .labelStyle(.iconOnly)
        .font(.system(size: 14)).fixedSize()
    }

    private func favorite(_ channel: MMChannel) -> some View {
        FavoriteControl(store: store, channel: channel, team: sidebarTeam, compact: true)
            .modifier(ConversationControlHover())
    }

    private func inbox(_ channel: MMChannel) -> some View {
        InboxRulePicker(store: store.inbox, channel: channel, compact: true)
            .labelStyle(.iconOnly).modifier(ConversationControlHover())
    }

    private func alerts(_ channel: MMChannel) -> some View {
        DesktopAlertPicker(store: store, channel: channel)
            .labelStyle(.iconOnly).modifier(ConversationControlHover())
    }

    private func expandThreads(_ channel: MMChannel) -> some View {
        @Bindable var inbox = store.inbox
        return Picker("Thread Layout", selection: $inbox.settings[expandThreads: channel.id]) {
            Label("Collapsed Threads", systemImage: "bubble.left.and.bubble.right").tag(false)
            Label("Expanded Threads", systemImage: "list.bullet").tag(true)
        }
        .pickerStyle(.segmented).labelStyle(.iconOnly)
        .help("Show collapsed threads or expand replies inline")
    }

    private func search(_ channel: MMChannel) -> some View {
        Button("Search", systemImage: "magnifyingglass") {
            panels.searchedChannel = panels.searchedChannel == channel.id ? nil : channel.id
        }.modifier(ConversationControlHover()).keyboardShortcut("f").help("Search in conversation")
    }

    private func pins(_ channel: MMChannel) -> some View {
        let showing = panels.pinnedChannel == channel.id
        return Button("Pinned Messages", systemImage: showing ? "pin.fill" : "pin") {
            thread = nil
            panels.pinnedChannel = showing ? nil : channel.id
        }.modifier(ConversationControlHover()).help("Pinned messages")
    }

    private func files(_ channel: MMChannel) -> some View {
        Button("Files", systemImage: "paperclip") { showFiles(channel.id) }
            .modifier(ConversationControlHover()).help("Files in this conversation")
    }

    private func readStatus(_ channel: MMChannel) -> some View {
        let unread = store.inbox.unread(in: channel) > 0 || store.inbox.unreadThreadReplies(in: channel) > 0
        return Menu("Read Status", systemImage: unread ? "envelope.badge" : "envelope") {
            Button("Show Unread Activity…", systemImage: "bubble.left.and.bubble.right") {
                activity = ChannelUnreadRequest(store: store, channel: channel)
            }
            Divider()
            MarkMessageUnreadButton(store: store, channel: channel)
            MarkConversationReadButton(store: store, channel: channel)
            if let thread, let followed = store.inbox.snapshot.threads[thread] {
                MarkConversationReadButton(store: store, channel: channel, thread: followed)
            }
        }.modifier(ConversationControlHover()).help("Show unread activity or change conversation read status")
            .popover(item: $activity) { request in
                ChannelUnreadActivity(store: store, request: request) { route in
                    activity = nil
                    open(route)
                }
            }
    }

    private var markInboxRead: some View {
        Button("Mark Inbox as Read", systemImage: "checkmark.circle") { Task { await store.inbox.markAllRead() } }
            .modifier(ConversationControlHover()).keyboardShortcut("a", modifiers: [.shift, .command]).disabled(store.inbox.items.isEmpty)
            .help("Mark everything in the Inbox as read (⇧⌘A)")
    }
}
