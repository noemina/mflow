import Foundation
import MFlowCore
import XCTest
@testable import MFlow

final class WorkspaceDiskTests: XCTestCase {
    private func user(_ id: String) throws -> MMUser {
        try JSONDecoder().decode(MMUser.self, from: JSONSerialization.data(withJSONObject: ["id": id, "username": id]))
    }

    private func channel(_ id: String) throws -> MMChannel {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": id, "team_id": "team", "type": "O", "name": id, "display_name": id, "last_post_at": 0
        ])
        return try JSONDecoder().decode(MMChannel.self, from: data)
    }

    private func post(_ id: Int, in channel: String, root: String? = nil, message: String = "message") -> MMPost {
        MMPost(pendingID: "p" + String(id), channelID: channel, userID: "me", message: message,
               rootID: root, createdAt: Date(timeIntervalSince1970: Double(id)))
    }

    func testFreshDatabaseSkipsJSONAndLoadsOnlyRequestedTimeline() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = root.appending(path: "me.json")
        try Data("ignored".utf8).write(to: legacy)
        let disk = WorkspaceDisk(root: root)
        XCTAssertNil(try disk.load("me"))

        var snapshot = try WorkspaceSnapshot(user: user("me"), channels: [channel("a"), channel("b")],
                                            history: ["a": (1...401).map { post($0, in: "a") },
                                                      "b": [post(500, in: "b", message: "Root title"),
                                                            post(501, in: "b", root: "p500", message: "A reply")]])
        snapshot.inbox = InboxSnapshot(userID: "me", localThreadReads: ["b": ["p500": Date(timeIntervalSince1970: 501)]])
        snapshot.inbox?.favorites = FavoriteDirectory(byTeam: ["team": ["a"]])
        try disk.save(snapshot)
        let reload = WorkspaceDisk(root: root)
        let saved = try XCTUnwrap(reload.load("me"))
        XCTAssertEqual(saved.inbox?.favorites, snapshot.inbox?.favorites)
        XCTAssertEqual(saved.inbox?.localThreadReads, snapshot.inbox?.localThreadReads)
        XCTAssertTrue(saved.history.isEmpty)
        XCTAssertEqual(saved.historyHasOlder, ["a": true, "b": false])
        let posts = try reload.history("me", channelID: "a")
        XCTAssertEqual(posts.count, 400)
        XCTAssertEqual(posts.first?.id, "p2")
        XCTAssertEqual(posts.last?.id, "p401")
        XCTAssertEqual(try reload.recentThreads("me")["b"], [TransferThread(id: "p500", title: "Root title")])
        XCTAssertEqual(try reload.searchPosts("me", text: "REPLY", before: nil) { _ in true }.map(\.id), ["p501"])
        XCTAssertEqual(try reload.searchPosts("me", text: "", before: Date(timeIntervalSince1970: 200), limit: 2) {
            $0.channelID == "a"
        }.map(\.id), ["p199", "p198"])

        var reduced = saved
        reduced.channels.removeLast()
        try reload.save(reduced, changes: WorkspaceChanges(channels: true))
        XCTAssertTrue(try reload.history("me", channelID: "b").isEmpty)
        XCTAssertNil(try reload.load("me")?.historyHasOlder["b"])
        XCTAssertEqual(try reload.history("me", channelID: "a").count, 400)
        XCTAssertNil(try reload.load("other"))
        try reload.remove("me")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertNil(try reload.load("me"))
    }

    func testSparseThreadDoesNotFillGapsAndSharesTheChannelRetentionLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WorkspaceDisk(root: root)
        let state = try WorkspaceSnapshot(user: user("me"), channels: [channel("a")],
                                          history: ["a": (1...399).map { post($0, in: "a") }])
        try disk.save(state)
        let full = [post(399, in: "a", message: "Edited root"),
                    post(400, in: "a", root: "p399", message: "Reply one"),
                    post(401, in: "a", root: "p399", message: "Reply two")]
        let committed = try await disk.saveThread(full, account: "me", channelID: "a", rootID: "p399")

        let timeline = try disk.history("me", channelID: "a")
        XCTAssertEqual(timeline.count, 398)
        XCTAssertEqual(timeline.first?.id, "p2")
        XCTAssertEqual(timeline.last?.message, "Edited root")
        XCTAssertEqual(committed.hasOlder, true)
        XCTAssertEqual(try disk.thread("me", channelID: "a", rootID: "p399"), full)
        XCTAssertEqual(try disk.recentThreads("me", channelID: "a")["a"]?.first?.title, "Edited root")
        XCTAssertEqual(try disk.searchPosts("me", text: "", before: nil, excludingTimelineChannels: ["a"]) { _ in true }.map(\.id),
                       ["p401", "p400"])

        try await disk.saveThread([full[0], full[2]], account: "me", channelID: "a", rootID: "p399")
        XCTAssertEqual(try disk.thread("me", channelID: "a", rootID: "p399").map(\.id), ["p399", "p401"])
        let edit = post(401, in: "a", root: "p399", message: "Edited reply")
        _ = try await disk.updateCachedPost(edit, removed: false, account: "me")
        XCTAssertEqual(try disk.thread("me", channelID: "a", rootID: "p399").last, edit)
        XCTAssertEqual(try disk.history("me", channelID: "a").last?.id, "p399")
        _ = try await disk.updateCachedPost(edit, removed: true, account: "me")
        XCTAssertEqual(try disk.thread("me", channelID: "a", rootID: "p399").map(\.id), ["p399"])
        try disk.remove("me")
        XCTAssertTrue(try disk.searchPosts("me", text: "", before: nil) { _ in true }.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testEnqueueCommitsDraftOutboxAndStagedOwnershipTogether() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WorkspaceDisk(root: root)
        let draft = MessageDraft(text: "Ready")
        let staged = StagedAttachment(id: UUID(), url: root.appending(path: "file"), name: "file", size: 4, pageCount: nil)
        var state = try WorkspaceSnapshot(user: user("me"), channels: [channel("a")], drafts: ["a": draft])
        try disk.save(state)
        try disk.withDatabase("me") { try $0.stage(staged, for: "a") }
        state.drafts.removeValue(forKey: "a")
        state.outbox = [QueuedMessage(id: draft.pendingID, channelID: "a", rootID: nil, text: draft.text, files: [staged], uploadedIDs: [])]

        // Force a failure after earlier draft/outbox writes, during the staging ownership transfer.
        try disk.withDatabase("me") {
            try $0.execute("CREATE TRIGGER fail_delete BEFORE DELETE ON staged_attachments BEGIN SELECT raise(ABORT, 'test'); END")
        }
        let changes = WorkspaceChanges(draftKeys: ["a"], outbox: true, detachedFileIDs: [staged.id.uuidString])
        XCTAssertThrowsError(try disk.save(state, changes: changes))
        XCTAssertEqual(try disk.load("me")?.drafts["a"]?.text, "Ready")
        XCTAssertEqual(try disk.load("me")?.outbox.count, 0)
        XCTAssertEqual(try disk.withDatabase("me") { try $0.loadAttachments().staging["a"]?.count }, 1)

        try disk.withDatabase("me") { try $0.execute("DROP TRIGGER fail_delete") }
        try disk.save(state, changes: changes)
        XCTAssertNil(try disk.load("me")?.drafts["a"])
        XCTAssertEqual(try disk.load("me")?.outbox.first?.files.first?.id, staged.id)
        XCTAssertNil(try disk.withDatabase("me") { try $0.loadAttachments().staging["a"] })
    }
}
