import Foundation
import MFlowCore

struct DraftConflict {
    // A missing draft means another client deleted the last synchronized version.
    let remote: MMDraft?
}

@MainActor
final class DraftSyncScheduler {
    private var task: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?

    func schedule(_ store: ChatStore) {
        deadline = .now.advanced(by: .milliseconds(800))
        guard task == nil else { return }
        task = Task { [weak store] in
            defer { if !Task.isCancelled { task = nil } }
            while let next = deadline {
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                guard deadline == next else { continue }
                deadline = nil
                guard let store, !Task.isCancelled else { return }
                await store.synchronizeDrafts()
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        deadline = nil
    }
}

extension ChatStore {
    func draftFileIDs(in key: String) -> [String] { drafts[key]?.fileIDs ?? [] }

    func draftRequiresMattermost(in key: String) -> Bool { drafts[key]?.base?.hasPostOptions == true }

    func editDraft(_ value: MessageDraft, in key: String) {
        var edit = value
        edit.needsSync = true
        edit.pendingID = UUID().uuidString
        drafts[key] = edit
        draftChanged(key)
        scheduleDraftSync()
    }

    func clearSubmittedDraft(in key: String, pendingID: String) {
        guard var draft = drafts[key], draft.pendingID == pendingID else { return }
        draft.text = ""
        draft.fileIDs = []
        editDraft(draft, in: key)
        draftConflicts[key] = nil
    }

    func removeDraftAttachment(_ id: String, in key: String) {
        guard var draft = drafts[key], draft.fileIDs.contains(id) else { return }
        draft.fileIDs.removeAll { $0 == id }
        editDraft(draft, in: key)
    }

    func resolveDraftConflict(in key: String, keepLocal: Bool) {
        guard let conflict = draftConflicts.removeValue(forKey: key), var local = drafts[key] else { return }
        if keepLocal {
            local.base = conflict.remote
            editDraft(local, in: key)
        } else {
            drafts[key] = conflict.remote.map(MessageDraft.init(remote:))
            draftChanged(key)
        }
    }

    // Only the scheduler calls this in production; one reconciliation owns all
    // outbound edits so slow replies cannot reorder two saves of the same draft.
    func synchronizeDrafts() async {
        guard let client, let user, !isOffline, !channels.isEmpty else { return }
        func current() -> Bool { self.client === client && !Task.isCancelled }
        do {
            let enabled = try await client.draftSyncEnabled(userID: user.id)
            guard current() else { return }
            draftSyncError = nil
            guard enabled else { draftConflicts = [:]; return }

            // The team drafts endpoint also returns teamless DMs and group DMs.
            // Only infer remote deletions after all team reads have succeeded.
            var teams = Set(channels.map(\.teamID).filter { !$0.isEmpty })
            if teams.isEmpty { teams = Set(try await client.teamIDs(userID: user.id)) }
            guard current(), !teams.isEmpty else { return }
            var remote: [String: MMDraft] = [:]
            for team in teams.sorted() {
                let page = try await client.drafts(userID: user.id, teamID: team)
                guard current() else { return }
                for draft in page where draft.userID == user.id && draft.updatedAt >= (remote[draft.key]?.updatedAt ?? 0) {
                    remote[draft.key] = draft
                }
            }

            for key in Set(remote.keys).union(drafts.keys).sorted() {
                guard current() else { return }
                do {
                    try await reconcileDraft(key, remote: remote[key], teams: teams, userID: user.id, client: client)
                } catch let error as MattermostError {
                    guard current() else { return }
                    // A rejected draft (for example, over the server's length limit)
                    // must not block unrelated drafts from reaching other devices.
                    guard case let .http(status, _) = error, [400, 403, 404, 413].contains(status) else { throw error }
                    draftSyncError = "Draft sync will retry. " + error.localizedDescription
                }
            }
        } catch {
            guard current() else { return }
            if case let MattermostError.http(status, _) = error, status == 501 || status == 404 {
                // Servers may disable synced drafts or have no drafts endpoint.
                draftConflicts = [:]
                return
            }
            draftSyncError = "Draft sync will retry. " + error.localizedDescription
        }
    }

    private func reconcileDraft(_ key: String, remote: MMDraft?, teams: Set<String>,
                                userID: String, client: MattermostClient) async throws {
        let parts = key.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let channel = channels.first(where: { $0.id == first }),
              channel.teamID.isEmpty || teams.contains(channel.teamID), !isSubmittingDraft(key) else { return }
        let local = drafts[key]
        if let remote, let previous = local?.base, remote.updatedAt < previous.updatedAt { return }

        guard let local, local.needsSync else {
            if local?.base != remote {
                drafts[key] = remote.map(MessageDraft.init(remote:))
                draftChanged(key)
            }
            draftConflicts[key] = nil
            return
        }
        if let remote, remote.message == local.text && remote.fileIDs == local.fileIDs {
            acceptDraft(remote, for: key, pendingID: local.pendingID)
            return
        }

        // A local clear can only delete the version it was based on.
        // If someone composed a replacement remotely, display that instead.
        if local.base?.revision != remote?.revision {
            if local.isEmpty {
                acceptDraft(remote, for: key, pendingID: local.pendingID)
            } else {
                draftConflicts[key] = DraftConflict(remote: remote)
            }
            return
        }

        draftConflicts[key] = nil
        let rootID = parts.count == 2 ? String(parts[1]) : ""
        let saved: MMDraft?
        if local.isEmpty {
            if remote != nil { try await client.deleteDraft(userID: userID, channelID: channel.id, rootID: rootID) }
            saved = nil
        } else {
            // Mattermost treats an empty-message upsert as a delete, even
            // with file IDs. Retain an attachment-only edit locally instead.
            guard !local.text.isEmpty else { return }
            let base = remote ?? MMDraft(userID: userID, channelID: channel.id, rootID: rootID)
            saved = try await client.upsertDraft(base.editing(text: local.text, fileIDs: local.fileIDs))
        }
        guard self.client === client, !Task.isCancelled else { return }
        acceptDraft(saved, for: key, pendingID: local.pendingID)
    }

    private func acceptDraft(_ remote: MMDraft?, for key: String, pendingID: String) {
        guard var local = drafts[key] else { return }
        if local.pendingID == pendingID {
            if let remote {
                local = MessageDraft(remote: remote)
                local.pendingID = pendingID
                drafts[key] = local
            } else {
                drafts[key] = nil
            }
        } else {
            // The user typed or sent again while the request was in flight.
            // Keep the new local edit and advance the base for the next write.
            local.base = remote
            drafts[key] = local
        }
        draftConflicts[key] = nil
        draftChanged(key)
    }
}
