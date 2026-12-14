#if MFLOW_TRANSCRIPT_BENCHMARK
import AppKit
@testable import MFlow
import MFlowCore

/// One window-owned toolbar. Commands record their destination without performing
/// writes, opening other windows or starting requests in the synthetic workspace.
@MainActor
final class BenchmarkToolbar: NSObject, NSToolbarDelegate {
    private typealias ID = NSToolbarItem.Identifier
    private let store: ChatStore
    private var history = NavigationHistory()
    let toolbar = NSToolbar(identifier: "BenchmarkConversation")
    private(set) var selectedID: String?
    private(set) var lastCommand: (label: String, channelID: String?)?
    private let controls = [
        ("back", "Back", "chevron.backward"), ("forward", "Forward", "chevron.forward"),
        ("favorite", "Favorites by Team", "star"), ("inbox", "Inbox", "tray.fill"),
        ("alerts", "Desktop notifications", "bell"), ("search", "Search", "magnifyingglass"),
        ("pins", "Pinned Messages", "pin"), ("files", "Files", "paperclip"),
        ("read", "Read Status", "envelope"), ("open", "Open in New Window", "macwindow.badge.plus")
    ]

    init(store: ChatStore) {
        self.store = store
        super.init()
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
    }

    var inboxEnabled: Bool { toolbar.items.first { $0.itemIdentifier == ID("inbox") }?.isEnabled == true }
    var readMenuChannelID: String? {
        let read = toolbar.items.first { $0.itemIdentifier == ID("read") } as? NSMenuToolbarItem
        return read?.menu.items.first?.representedObject as? String
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let ids = controls.map { ID($0.0) }
        return [.toggleSidebar, .sidebarTrackingSeparator, ids[0], ids[1], .flexibleSpace] + Array(ids.dropFirst(2))
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let (key, title, symbol) = controls.first(where: { $0.0 == id.rawValue }) else { return nil }
        let choices: [String] = switch key {
        case "inbox": InboxRule.allCases.map(\.title)
        case "alerts": DesktopAlerts.allCases.map(\.title)
        case "read": ["Show Unread Activity…", "", "Mark Conversation as Unread", "Mark Conversation as Read"]
        default: []
        }
        let item: NSToolbarItem
        if choices.isEmpty {
            item = NSToolbarItem(itemIdentifier: id)
            item.target = self
            item.action = #selector(record(_:))
            item.isNavigational = key == "back" || key == "forward"
        } else {
            let menu = NSMenuToolbarItem(itemIdentifier: id)
            menu.showsIndicator = key == "read"
            menu.menu = NSMenu(title: title)
            menu.menu.autoenablesItems = false
            for (i, choice) in choices.enumerated() {
                if choice.isEmpty { menu.menu.addItem(.separator()); continue }
                let entry = menu.menu.addItem(withTitle: choice, action: #selector(record(_:)), keyEquivalent: key == "inbox" ? String(i) : "")
                entry.target = self
                if key == "inbox" { entry.keyEquivalentModifierMask = [.option, .command] }
            }
            item = menu
        }
        item.autovalidates = false
        item.label = title
        item.paletteLabel = title
        item.toolTip = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return item
    }

    func select(_ channel: MMChannel) {
        selectedID = channel.id
        history.visit(WorkspacePlace(route: .channel(channel.id)))
        let inbox = store.inbox
        let rule = inbox.rule(for: channel)
        let props = inbox.memberships[channel.id]?.notifyProps ?? [:]
        let alerts = DesktopAlerts(props: props)
        let muted = alerts == .inherited && props["mark_unread"] == "mention"
        let unread = inbox.unread(in: channel) > 0 || inbox.unreadThreadReplies(in: channel) > 0
        let starred = !store.visibleFavorites.teams(for: channel.id).isEmpty
        for item in toolbar.items {
            let entries = (item as? NSMenuToolbarItem)?.menu.items ?? []
            for entry in entries where !entry.isSeparatorItem { entry.representedObject = channel.id }
            switch item.itemIdentifier.rawValue {
            case "back": item.isEnabled = history.canGoBack
            case "forward": item.isEnabled = history.canGoForward
            case "favorite":
                item.label = channel.isDM ? "Favorites by Team" : (starred ? "Remove from Favorites" : "Add to Favorites")
                item.toolTip = item.label
                item.image = NSImage(systemSymbolName: starred ? "star.fill" : "star", accessibilityDescription: item.label)
                item.isEnabled = !store.isOffline && (channel.isDM ? !store.favoriteTeams.isEmpty : inbox.favorites.byTeam[channel.teamID] != nil)
            case "inbox":
                item.isEnabled = !channel.isDM
                item.image = NSImage(systemSymbolName: rule == .off ? "tray" : "tray.fill", accessibilityDescription: item.label)
                item.toolTip = "Inbox on this Mac · " + rule.title
                for (entry, option) in zip(entries, InboxRule.allCases) {
                    entry.state = rule == option ? .on : .off
                    entry.isEnabled = !channel.isDM
                }
            case "alerts":
                item.isEnabled = !store.isOffline && !inbox.savingNotifications && inbox.memberships[channel.id] != nil
                item.image = NSImage(systemSymbolName: muted || alerts == .none ? "bell.slash" : "bell", accessibilityDescription: item.label)
                item.toolTip = "Mattermost desktop notifications · " + alerts.title
                for (entry, option) in zip(entries, DesktopAlerts.allCases) { entry.state = alerts == option ? .on : .off }
            case "read":
                item.image = NSImage(systemSymbolName: unread ? "envelope.badge" : "envelope", accessibilityDescription: item.label)
                for entry in entries.dropFirst(2) { entry.isEnabled = !store.isOffline }
            default: break
            }
        }
    }

    @objc private func record(_ sender: Any) {
        if let item = sender as? NSMenuItem { lastCommand = (item.title, item.representedObject as? String) }
        if let item = sender as? NSToolbarItem { lastCommand = (item.label, selectedID) }
    }
}
#endif
