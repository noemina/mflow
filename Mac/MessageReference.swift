import MFlowCore
import SwiftUI

enum MessageReference: Equatable, Sendable {
    case person(String)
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
        case let .person(name): URL(string: "mflow-reference://user")!.appending(component: name)
        case let .channel(name): URL(string: "mflow-reference://channel")!.appending(component: name)
        }
    }

    init?(url: URL) {
        guard url.scheme == "mflow-reference", url.pathComponents.count == 2 else { return nil }
        let name = url.lastPathComponent
        switch url.host {
        case "user": self = .person(name)
        case "channel": self = .channel(name)
        default: return nil
        }
    }
}

extension EnvironmentValues {
    @Entry var messageTeamID = ""
}

extension View {
    func messageReferenceNavigation(store: ChatStore, open: @escaping (JumpRoute) -> Void) -> some View {
        modifier(MessageReferenceNavigation(store: store, open: open))
    }
}

private struct MessageReferenceNavigation: ViewModifier {
    let store: ChatStore
    let open: (JumpRoute) -> Void
    @Environment(\.openURL) private var openURL
    @State private var channelChoices: [MMChannel] = []
    @State private var choosingTeam = false
    @State private var openingPerson: Task<Void, Never>?

    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            guard let reference = MessageReference(url: url) else {
                openURL(url)
                return .handled
            }
            let teamID = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "team" }?.value ?? ""
            openingPerson?.cancel()
            switch reference {
            case let .person(name):
                openingPerson = Task { await openPerson(name) }
            case let .channel(name):
                let matches = store.channels.filter {
                    !$0.isDM && (teamID.isEmpty || teamID == $0.teamID) && $0.name.caseInsensitiveCompare(name) == .orderedSame
                }
                if matches.count == 1, let channel = matches.first { open(.channel(channel.id)) }
                else if matches.count > 1 {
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
                Button(channel.teamDisplayName ?? channel.teamSlug ?? channel.teamID) { open(.channel(channel.id)) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onDisappear { openingPerson?.cancel() }
    }

    private func openPerson(_ username: String) async {
        guard let me = store.user, let client = store.client else { return }
        do {
            let person: MMUser
            if let known = store.users.values.first(where: { $0.username.caseInsensitiveCompare(username) == .orderedSame })
                ?? store.inbox.authors.values.first(where: { $0.username.caseInsensitiveCompare(username) == .orderedSame }) {
                person = known
            } else if let found = try await client.user(named: username) {
                person = found
            } else { throw TransferFailure("Couldn’t find @\(username) in this workspace.") }
            try Task.checkCancellation()
            guard store.client === client else { return }
            if let channel = store.sidebarDirect.first(where: { $0.directPartnerID(for: me.id) == person.id }) {
                open(.channel(channel.id))
                return
            }
            let channel = try await client.openDirectMessage(with: person.id, userID: me.id)
            try Task.checkCancellation()
            guard store.client === client else { return }
            await store.reloadChannels()
            try Task.checkCancellation()
            if store.client === client, store.channel(withID: channel.id) != nil { open(.channel(channel.id)) }
        } catch {
            if !Task.isCancelled, store.client === client { store.showError(error) }
        }
    }
}
