import Foundation
import MFlowCore
import XCTest
@testable import MFlow

final class AttachmentCacheTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func file(_ id: String) -> MMFile {
        MMFile(id: id, name: id + ".pdf", size: 10, mimeType: "application/pdf", fileExtension: "pdf")
    }

    private func payload(_ size: Int, in directory: URL) throws -> URL {
        let url = directory.appending(component: UUID().uuidString)
        try Data(repeating: 17, count: size).write(to: url)
        return url
    }

    func testAbandonedTransfersAreClearedOnRestartAndSignOutForTheirAccount() async throws {
        let root = try temporaryDirectory()
        let cache = AttachmentCache(root: root, accountID: "one")
        let other = AttachmentCache(root: root, accountID: "two")
        let abandoned = try await cache.transferFile()
        let concurrent = try await other.transferFile()
        try Data("partial".utf8).write(to: abandoned.url)
        try Data("partial".utf8).write(to: concurrent.url)
        await cache.invalidate()

        let reopened = AttachmentCache(root: root, accountID: "one")
        let pending = try await reopened.transferFile()
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.url.path))
        try Data("partial".utf8).write(to: pending.url)
        try await reopened.purge()
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: concurrent.url.path))
        withExtendedLifetime((abandoned, pending, concurrent)) {}
    }

    func testBudgetsAreIndependentAndRecencySurvivesRestart() async throws {
        let root = try temporaryDirectory()
        let policy = AttachmentCache.Policy(limit: 11, trimTo: 8, maxIdle: 3600)
        let date = Date.now
        let fileA = file("a"), fileB = file("b"), fileC = file("c")
        let source = try payload(4, in: root)
        let cache = AttachmentCache(root: root, accountID: "one", thumbnails: policy, originals: policy, now: { date })
        let a = try await cache.store(.thumbnail, file: fileA, copying: source)
        let b = try await cache.store(.thumbnail, file: fileB, copying: source)
        let original = try await cache.store(.original, file: fileB, copying: source)
        await cache.release(a)
        await cache.release(b)
        await cache.release(original)
        await cache.invalidate()

        // A new display of A updates its persisted last-use date; B is now the victim.
        let touched = AttachmentCache(root: root, accountID: "one", thumbnails: policy, originals: policy,
                                      now: { date.addingTimeInterval(1) })
        let read = try await touched.acquire(.thumbnail, file: fileA)
        let lease = try XCTUnwrap(read)
        await touched.release(lease)
        await touched.invalidate()
        let reopened = AttachmentCache(root: root, accountID: "one", thumbnails: policy, originals: policy,
                                       now: { date.addingTimeInterval(2) })
        let c = try await reopened.store(.thumbnail, file: fileC, copying: source)
        await reopened.release(c)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: c.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.url.path))
    }

    func testOldUnprotectedFilesExpireAndNamedLegacyOriginalIsReused() async throws {
        let root = try temporaryDirectory()
        let legacy = root.appending(path: "one/figure/figure.pdf")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("example".utf8).write(to: legacy)
        let date = Date.now
        let policy = AttachmentCache.Policy(limit: 30, trimTo: 20, maxIdle: 100)
        let cache = AttachmentCache(root: root, accountID: "one", originals: policy, now: { date })
        let item = try await cache.acquire(.original, file: file("figure"))
        let held = try XCTUnwrap(item)
        XCTAssertEqual(held.url.resolvingSymlinksInPath(), legacy.resolvingSymlinksInPath())
        await cache.release(held)
        await cache.invalidate()

        let later = AttachmentCache(root: root, accountID: "one", originals: policy, now: { date.addingTimeInterval(101) })
        let miss = try await later.acquire(.original, file: file("figure"))
        XCTAssertNil(miss)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testOversizeIsAvailableUntilLastReleaseAndDoesNotDisplaceCache() async throws {
        let root = try temporaryDirectory()
        let cache = AttachmentCache(root: root, accountID: "one", originals: .init(limit: 10, trimTo: 8, maxIdle: 3600))
        let small = try await cache.store(.original, file: file("small"), copying: payload(8, in: root))
        await cache.release(small)
        let one = try await cache.store(.original, file: file("big"), copying: payload(30, in: root))
        let alsoHeld = try await cache.acquire(.original, file: file("big"))
        let two = try XCTUnwrap(alsoHeld)
        await cache.release(one)
        try await cache.sweep()
        XCTAssertTrue(FileManager.default.fileExists(atPath: two.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: small.url.path))
        await cache.release(two)
        XCTAssertFalse(FileManager.default.fileExists(atPath: two.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: small.url.path))
    }

    func testOverBudgetCacheKeepsActiveFilesAndTrimsOnRelease() async throws {
        let root = try temporaryDirectory()
        let cache = AttachmentCache(root: root, accountID: "one", originals: .init(limit: 10, trimTo: 8, maxIdle: 3600))
        let source = try payload(6, in: root)
        let a = try await cache.store(.original, file: file("a"), copying: source)
        let b = try await cache.store(.original, file: file("b"), copying: source)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.url.path))
        await cache.release(a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.url.path))
        await cache.release(b)
    }

    func testRevocationOverridesLeasesAndStaleReleaseCannotUnlinkReplacement() async throws {
        let root = try temporaryDirectory()
        let source = try payload(8, in: root)
        let cache = AttachmentCache(root: root, accountID: "one", originals: .init(limit: 4, trimTo: 3, maxIdle: 3600))
        let old = try await cache.store(.original, file: file("figure"), copying: source)
        let thumbnail = try await cache.store(.thumbnail, file: file("figure"), copying: source)
        try await cache.remove(fileID: "figure")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: thumbnail.url.path))
        let new = try await cache.store(.original, file: file("figure"), copying: source)
        await cache.release(old)
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.url.path))
        try await cache.purge()
        await cache.release(new)
        do {
            _ = try await cache.store(.thumbnail, file: file("figure"), copying: source)
            XCTFail("A purged session must not repopulate the account directory")
        } catch is CancellationError {}
    }
}
