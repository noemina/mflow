import MFlowCore
import SwiftUI

enum MessageReference: Equatable, Sendable {
    case person(String)
    case author(String)
    case channel(String)

    init?(token: Substring) {
        let name = String(token.dropFirst())
        guard !name.isEmpty else { return nil }
        switch token.first {
        case "@":
            guard !["all", "channel", "here"].contains(name.lowercased()) else { return nil }
            self = .person(name)
        case "#", "~":
            guard token.first != "#" || !name.allSatisfy(\.isNumber) else { return nil }
            self = .channel(name)
        default: return nil
        }
    }

    var url: URL {
        switch self {
        case let .author(id): URL(string: "mflow-reference://author")!.appending(component: id)
        case let .person(name): URL(string: "mflow-reference://user")!.appending(component: name)
        case let .channel(name): URL(string: "mflow-reference://channel")!.appending(component: name)
        }
    }

    var newWindowURL: URL { url.appending(queryItems: [.init(name: "window", value: "new")]) }

    init?(url: URL) {
        guard url.scheme == "mflow-reference", url.pathComponents.count == 2 else { return nil }
        let name = url.lastPathComponent
        switch url.host {
        case "author": self = .author(name)
        case "user": self = .person(name)
        case "channel": self = .channel(name)
        default: return nil
        }
    }
}

extension EnvironmentValues {
    @Entry var profileStore: ChatStore? = nil
    @Entry var messageTeamID = ""
}

extension View {
    func messageReferenceNavigation(store: ChatStore, openInWindow: ((JumpRoute) -> Void)? = nil, open: @escaping (JumpRoute) -> Void) -> some View {
        modifier(MessageReferenceNavigation(store: store, openInWindow: openInWindow, open: open))
    }
}

private struct MessageReferenceNavigation: ViewModifier {
    let store: ChatStore
    let openInWindow: ((JumpRoute) -> Void)?
    let open: (JumpRoute) -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow
    @State private var choosingForWindow = false
    @State private var channelChoices: [MMChannel] = []
    @State private var choosingTeam = false
    @State private var openingPerson: Task<Void, Never>?

    func body(content: Content) -> some View {
        content.environment(\.profileStore, store).environment(\.openURL, OpenURLAction { url in
            guard let reference = MessageReference(url: url) else {
                openURL(url)
                return .handled
            }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let teamID = items.first { $0.name == "team" }?.value ?? ""
            let newWindow = items.contains { $0.name == "window" && $0.value == "new" }
            openingPerson?.cancel()
            switch reference {
            case .person, .author:
                openingPerson = Task { await openPerson(reference, newWindow: newWindow) }
            case let .channel(name):
                let matches = store.channels.filter {
                    !$0.isDM && (teamID.isEmpty || teamID == $0.teamID) && $0.name.caseInsensitiveCompare(name) == .orderedSame
                }
                if matches.count == 1, let channel = matches.first { show(channel, newWindow: newWindow) }
                else if matches.count > 1 {
                    choosingForWindow = newWindow
                    channelChoices = matches.sorted { ($0.teamDisplayName ?? $0.teamID) < ($1.teamDisplayName ?? $1.teamID) }
                    choosingTeam = true
                } else if !teamID.isEmpty, let slug = store.channels.first(where: { $0.teamID == teamID && $0.teamSlug != nil })?.teamSlug {
                    openURL(DesktopLogin.server.appending(component: slug).appending(component: "channels").appending(component: name))
                } else { store.showError(TransferFailure("Couldn’t find the channel ~\(name) in this workspace.")) }
            }
            return .handled
        })
        .confirmationDialog("Choose a team for this channel", isPresented: $choosingTeam, titleVisibility: .visible) {
            ForEach(channelChoices) { channel in
                Button(channel.teamDisplayName ?? channel.teamSlug ?? channel.teamID) { show(channel, newWindow: choosingForWindow) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onDisappear { openingPerson?.cancel() }
    }

    private func show(_ channel: MMChannel, newWindow: Bool) {
        let route = JumpRoute.channel(channel.id)
        if !newWindow { open(route) }
        else if let openInWindow { openInWindow(route) }
        else { openWindow(id: "conversation", value: route) }
    }

    private func openPerson(_ reference: MessageReference, newWindow: Bool) async {
        guard let me = store.user, let client = store.client else { return }
        do {
            let id: String
            switch reference {
            case .author(let userID): id = userID
            case .person(let username):
                guard let person = try await store.profile(for: reference) else {
                    throw TransferFailure("Couldn’t find @\(username) in this workspace.")
                }
                id = person.id
            case .channel: return
            }
            try Task.checkCancellation()
            guard store.client === client else { return }
            if let channel = store.sidebarDirect.first(where: { $0.directPartnerID(for: me.id) == id }) {
                show(channel, newWindow: newWindow)
                return
            }
            let channel = try await client.openDirectMessage(with: id, userID: me.id)
            try Task.checkCancellation()
            guard store.client === client else { return }
            await store.reloadChannels()
            try Task.checkCancellation()
            if store.client === client, store.channel(withID: channel.id) != nil { show(channel, newWindow: newWindow) }
        } catch {
            if !Task.isCancelled, store.client === client { store.showError(error) }
        }
    }
}
