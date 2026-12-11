import Foundation
import MFlowCore
import Observation

@MainActor
@Observable
final class ChatStore {
    private(set) var user: MMUser?
    private(set) var channels: [MMChannel] = []
    private(set) var selectedID: String?
    private(set) var posts: [MMPost] = []
    private(set) var users: [String: MMUser] = [:]
    private(set) var isSigningIn = false
    private(set) var isLoadingChannels = false
    private(set) var isLoadingPosts = false
    private(set) var isLoadingOlder = false
    private(set) var canLoadOlder = false
    private(set) var errorMessage: String?

    private struct Draft {
        let text: String
        let pendingID = UUID().uuidString
    }

    private var drafts: [String: Draft] = [:]
    private var sending: Set<String> = []
    private var client: MattermostClient?
    private var selectionVersion = 0
    private var fetchingRecent = false
    private var hasLoadedTimeline = false
    private let browser = BrowserSignIn()
    private var signInTask: Task<Void, Never>?

    var isSending: Bool { selectedID.map(sending.contains) ?? false }
    var draft: String {
        get { selectedID.flatMap { drafts[$0]?.text } ?? "" }
        set {
            guard let selectedID, newValue != draft else { return }
            drafts[selectedID] = newValue.isEmpty ? nil : Draft(text: newValue)
        }
    }

    func signIn() {
        guard !isSigningIn, user == nil else { return }
        isSigningIn = true
        errorMessage = nil
        signInTask = Task {
            defer { isSigningIn = false; signInTask = nil }
            do {
                let token = try await browser.signIn()
                try Task.checkCancellation()
                let client = try MattermostClient(server: DesktopLogin.server, token: token)
                try await connect(client)
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        browser.cancel()
    }

    func connect(_ client: MattermostClient) async throws {
        let me = try await client.currentUser()
        try Task.checkCancellation()
        self.client = client
        users = [me.id: me]
        user = me
    }

    func signOut() async {
        guard let client else { return }
        clearSession()
        do {
            try await client.logout()
        } catch {
            if self.client == nil, !isSigningIn, (error as? MattermostError)?.isUnauthorized != true {
                errorMessage = "Signed out on this Mac. CERN could not confirm that the server session was revoked."
            }
        }
    }

    func dismissError() { errorMessage = nil }

    private func clearSession() {
        client = nil
        user = nil
        channels = []
        users = [:]
        drafts = [:]
        sending = []
        isLoadingChannels = false
        errorMessage = nil
        changeSelection(to: nil)
    }

    func select(_ channelID: String) {
        guard selectedID != channelID, channels.contains(where: { $0.id == channelID }) else { return }
        changeSelection(to: channelID)
    }

    private func changeSelection(to channelID: String?) {
        selectionVersion += 1
        selectedID = channelID
        posts = []
        fetchingRecent = false
        hasLoadedTimeline = false
        isLoadingPosts = channelID != nil
        canLoadOlder = false
        isLoadingOlder = false
        errorMessage = nil
    }

    // SwiftUI cancels these tasks when the account or selected conversation changes.
    func watchChannels() async {
        guard let session = client else { return }
        repeat {
            await reloadChannels()
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
        } while client === session && !Task.isCancelled
    }

    func watchConversation() async {
        let version = selectionVersion
        guard selectedID != nil else { return }
        repeat {
            await reloadPosts()
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
        } while selectionVersion == version && !Task.isCancelled
    }

    func refresh() async {
        dismissError()
        await reloadChannels()
        await reloadPosts()
    }

    func reloadChannels() async {
        guard let client, let user, !isLoadingChannels else { return }
        isLoadingChannels = true
        defer { if self.client === client { isLoadingChannels = false } }
        do {
            let updated = try await client.channels(for: user.id)
            guard self.client === client, !Task.isCancelled else { return }
            channels = updated
            if !updated.contains(where: { $0.id == selectedID }) {
                changeSelection(to: updated.first?.id)
            }
        } catch { report(error, from: client) }
    }

    func reloadPosts() async {
        guard let client, let id = selectedID, !fetchingRecent else { return }
        let version = selectionVersion
        let existingIDs = Set(posts.map(\.id))
        fetchingRecent = true
        defer {
            if selectionVersion == version { fetchingRecent = false; isLoadingPosts = false }
        }
        do {
            let page = try await client.postPage(in: id)
            guard selectionVersion == version, !Task.isCancelled else { return }

            // Replace the refreshed range to reflect edits and deletions. If a busy
            // channel moved by a whole page while asleep, start a contiguous window.
            let recent = page.posts
            let overlaps = !existingIDs.isDisjoint(with: recent.map(\.id))
            let previous = posts.filter { post in
                if page.hasOlder && overlaps, let oldest = recent.first,
                   (post.createdAt, post.id) < (oldest.createdAt, oldest.id) {
                    return true
                }
                // A successful concurrent send may be newer than this snapshot.
                return !existingIDs.contains(post.id) && recent.last.map { post.createdAt >= $0.createdAt } != false
            }
            if !hasLoadedTimeline || !page.hasOlder || !overlaps { canLoadOlder = page.hasOlder }
            hasLoadedTimeline = true
            posts = merged(previous, recent)
            isLoadingPosts = false
            await loadAuthors(of: recent, client: client)
        } catch { if selectionVersion == version { report(error, from: client) } }
    }

    func loadOlder() async {
        guard let client, let id = selectedID, let first = posts.first, canLoadOlder, !isLoadingOlder else { return }
        let version = selectionVersion
        isLoadingOlder = true
        defer { if selectionVersion == version { isLoadingOlder = false } }
        do {
            let page = try await client.postPage(in: id, before: first.id)
            guard selectionVersion == version, posts.contains(where: { $0.id == first.id }), !Task.isCancelled else { return }
            posts = merged(posts, page.posts)
            canLoadOlder = page.hasOlder
            await loadAuthors(of: page.posts, client: client)
        } catch { if selectionVersion == version { report(error, from: client) } }
    }

    func send() async {
        guard let client, let id = selectedID, let submitted = drafts[id],
              !submitted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              sending.insert(id).inserted else { return }
        defer { if self.client === client { sending.remove(id) } }
        errorMessage = nil
        do {
            let post = try await client.send(submitted.text, in: id, pendingPostID: submitted.pendingID)
            guard self.client === client else { return }
            if drafts[id]?.pendingID == submitted.pendingID { drafts.removeValue(forKey: id) }
            if selectedID == id { posts = merged(posts, [post]) }
        } catch {
            let name = channels.first(where: { $0.id == id })?.displayName ?? "the conversation"
            report(error, from: client, context: "Send to \(name) was not confirmed. Check the conversation before retrying.")
        }
    }

    private func loadAuthors(of page: [MMPost], client: MattermostClient) async {
        let missing = Set(page.map(\.userID)).subtracting(users.keys).filter { !$0.isEmpty }
        guard !missing.isEmpty else { return }
        do {
            let authors = try await client.users(ids: Array(missing))
            guard self.client === client else { return }
            users.merge(authors) { _, new in new }
        } catch {
            // Missing names can be retried on the next refresh without hiding messages.
            if (error as? MattermostError)?.isUnauthorized == true { report(error, from: client) }
        }
    }

    private func merged(_ existing: [MMPost], _ incoming: [MMPost]) -> [MMPost] {
        var byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        for post in incoming { byID[post.id] = post }
        return byID.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    private func report(_ error: Error, from source: MattermostClient, context: String? = nil) {
        guard client === source, !Task.isCancelled else { return }
        if (error as? MattermostError)?.isUnauthorized == true {
            clearSession()
            errorMessage = "Your CERN Mattermost session expired. Sign in again to continue."
        } else {
            errorMessage = [context, error.localizedDescription].compactMap { $0 }.joined(separator: " ")
        }
    }
}
