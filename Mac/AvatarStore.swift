import AppKit
import MFlowCore
import SwiftUI

/// Profile pictures and team icons, fetched once per session through the signed-in client.
@MainActor
@Observable
final class AvatarStore {
    private(set) var images: [String: NSImage] = [:]
    @ObservationIgnored private var requested: Set<String> = []
    @ObservationIgnored private var retryAfter: [String: Date] = [:]
    @ObservationIgnored private var client: MattermostClient?
    /// Known upload timestamps let us reuse a versioned disk cache across sessions.
    @ObservationIgnored var knownUser: (String) -> MMUser? = { _ in nil }
    @ObservationIgnored private let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appending(path: "MFlow/avatars", directoryHint: .isDirectory)

    func configure(client: MattermostClient?) {
        guard self.client !== client else { return }
        self.client = client
        requested = []
        retryAfter = [:]
        images = [:]
    }

    func userImage(_ id: String) -> NSImage? {
        let version = knownUser(id)?.pictureVersion ?? 0
        let key = "u-\(id)-\(version)"
        if let image = images[key] { return image }
        guard !id.isEmpty, let client, (retryAfter[key] ?? .distantPast) <= .now,
              requested.insert(key).inserted else { return nil }
        Task {
            defer { if self.client === client { requested.remove(key) } }
            let file = version > 0 ? directory?.appending(component: key) : nil
            if let file, let cached = NSImage(contentsOf: file) { store(cached, key, client); return }
            guard let data = try? await client.profileImage(userID: id), let image = NSImage(data: data) else {
                if self.client === client { retryAfter[key] = .now.addingTimeInterval(15) }
                return
            }
            guard self.client === client else { return }
            store(image, key, client)
            if let file, let directory {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
            }
        }
        return nil
    }

    func teamImage(_ id: String) -> NSImage? {
        let key = "t-" + id
        if let image = images[key] { return image }
        guard !id.isEmpty, let client, requested.insert(key).inserted else { return nil }
        Task {
            guard let data = try? await client.teamIcon(teamID: id), let image = NSImage(data: data) else { return }
            store(image, key, client)
        }
        return nil
    }

    private func store(_ image: NSImage, _ key: String, _ source: MattermostClient) {
        if client === source { images[key] = image }
    }
}

struct WorkspaceAvatar: View {
    let name: String
    let id: String
    let size: CGFloat
    /// The person whose picture to show. Leave nil for a group or a system author.
    var user: String? = nil
    @Environment(AvatarStore.self) private var avatars: AvatarStore?

    var body: some View {
        if let user, let image = avatars?.userImage(user) {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                .frame(width: size, height: size).clipShape(Circle())
                .accessibilityHidden(true)
        } else {
            let colors: [Color] = [.teal, .purple, .indigo, .blue, .pink, .brown]
            let tint = colors[id.utf8.reduce(0) { ($0 + Int($1)) % colors.count }]
            let words = name.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            let initials = words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
            Text(verbatim: initials.isEmpty ? "?" : initials)
                .font(.system(size: size * 0.37, weight: .semibold, design: .rounded))
                .foregroundStyle(.white).frame(width: size, height: size).background(tint, in: Circle())
                .accessibilityHidden(true)
        }
    }
}

/// A team's own icon, or a tinted tile with its initials when it has none.
struct TeamIcon: View {
    let team: WorkspaceTeam
    let size: CGFloat
    @Environment(AvatarStore.self) private var avatars: AvatarStore?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28)
        if let image = avatars?.teamImage(team.id) {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                .frame(width: size, height: size).clipShape(shape)
                .accessibilityHidden(true)
        } else {
            let colors: [Color] = [.teal, .blue, .purple, .orange, .green, .pink, .indigo, .brown]
            let tint = colors[team.id.utf8.reduce(0) { ($0 + Int($1)) % colors.count }]
            let words = team.name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            let initials = words.count > 1 ? words.prefix(2).compactMap(\.first).map(String.init).joined() : String(team.name.prefix(2))
            Text(verbatim: initials.uppercased())
                .font(.system(size: size * 0.38, weight: .bold, design: .rounded))
                .foregroundStyle(.white).frame(width: size, height: size).background(tint.gradient, in: shape)
                .accessibilityHidden(true)
        }
    }
}
