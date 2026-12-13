import AppKit
import Foundation
import os
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

/// Request-level checks exercise browsing and opening with independently observable thumbnail and original URLs.
@MainActor
final class AttachmentTransferPolicyTests: XCTestCase {
    private struct Fixture {
        let store: AttachmentStore
        let directory: URL
        let network: PreviewProtocol.Server
        let pdf = MMFile(id: "figure", name: "Detector.pdf", size: 2048, mimeType: "application/pdf", fileExtension: "pdf")
        let image = MMFile(id: "image", name: "Detector.png", size: 2048, mimeType: "image/png", fileExtension: "png")
    }

    private func fixture(holdOriginal: Bool = false) throws -> Fixture {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pdf = root.appending(component: "source.pdf")
        try AttachmentTests.pdf(at: pdf)
        let server = PreviewProtocol.Server(pdf: try Data(contentsOf: pdf), holdOriginal: holdOriginal)
        let host = UUID().uuidString.lowercased() + ".invalid"
        PreviewProtocol.servers.withLock { $0[host] = server }
        addTeardownBlock {
            server.releaseOriginal.signal()
            PreviewProtocol.servers.withLock { $0[host] = nil }
            try? FileManager.default.removeItem(at: root)
        }
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [PreviewProtocol.self]
        let client = try MattermostClient(server: XCTUnwrap(URL(string: "https://" + host)), token: "fixture", configuration: session)
        let store = AttachmentStore(cacheRoot: root.appending(component: "cache"), supportRoot: root.appending(component: "support"))
        store.configure(client: client, accountID: "me")
        return Fixture(store: store, directory: root, network: server)
    }

    func testVisiblePDFProducesReusableCompressedThumbnailWithoutRetainingOriginal() async throws {
        let fixture = try fixture()
        await fixture.store.prepare(fixture.pdf)
        let preview = try XCTUnwrap(fixture.store.thumbnailURLs[fixture.pdf.id])
        XCTAssertNotNil(NSImage(contentsOf: preview))
        XCTAssertEqual(fixture.store.info(for: fixture.pdf)?.isPlot, true)
        XCTAssertNil(fixture.store.localFiles[fixture.pdf.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appending(path: "cache/me/figure/Detector.pdf").path))
        await fixture.store.prepare(fixture.pdf)
        XCTAssertEqual(fixture.network.requests.withLock { $0.filter { $0 == "/api/v4/files/figure" }.count }, 1)
    }

    func testScrollingRequestsOnlyVisibleAttachmentSources() async throws {
        let fixture = try fixture()
        let content = ScrollView {
            VStack(spacing: 0) {
                AttachmentThumbnail(file: fixture.image, store: fixture.store).frame(height: 100)
                Color.clear.frame(height: 900)
                AttachmentThumbnail(file: fixture.pdf, store: fixture.store).frame(height: 100)
            }
        }
        let controller = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 350, height: 200))
        window.orderFront(nil)
        defer { window.close() }

        func waitForThumbnail(_ file: MMFile) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while fixture.store.thumbnailURLs[file.id] == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotNil(fixture.store.thumbnailURLs[file.id])
        }
        try await waitForThumbnail(fixture.image)
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/image/thumbnail"])

        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        let scroll = try XCTUnwrap(scrollView(in: controller.view))
        let document = try XCTUnwrap(scroll.documentView)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? document.bounds.height - scroll.contentView.bounds.height : 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForThumbnail(fixture.pdf)
        XCTAssertNil(fixture.store.localFiles[fixture.pdf.id])
    }

    func testVisibleImageUsesOnlyServerThumbnail() async throws {
        let fixture = try fixture()
        await fixture.store.prepare(fixture.image)
        let preview = try XCTUnwrap(fixture.store.thumbnailURLs[fixture.image.id])
        XCTAssertNotNil(NSImage(contentsOf: preview))
        XCTAssertNil(fixture.store.localFiles[fixture.image.id])
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/image/thumbnail"])
    }

    func testInlineImageRequestsOnlyPreview() async throws {
        let fixture = try fixture()
        await fixture.store.prepare(fixture.image, preferPreview: true)
        XCTAssertNotNil(fixture.store.thumbnailURL(for: fixture.image))
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/image/preview"])
    }

    func testInlineImageUpgradesCachedThumbnailAndReusesPreview() async throws {
        let fixture = try fixture()
        await fixture.store.prepare(fixture.image)
        let icon = try XCTUnwrap(fixture.store.thumbnailURLs[fixture.image.id])
        for _ in 0..<2 {
            let lease = await fixture.store.acquireVisibleThumbnail(fixture.image, allowOriginal: true, preferPreview: true)
            let preview = try XCTUnwrap(lease)
            XCTAssertNotEqual(preview.url, icon)
            XCTAssertNotNil(NSImage(contentsOf: preview.url))
            preview.release()
        }
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/image/thumbnail", "/api/v4/files/image/preview"])
    }

    func testMissingPreviewFallsBackToThumbnailWithoutOriginal() async throws {
        let fixture = try fixture()
        let image = MMFile(id: "small", name: "small.png", size: 120, mimeType: "image/png", fileExtension: "png")
        await fixture.store.prepare(image, preferPreview: true)
        await fixture.store.prepare(image, preferPreview: true)
        XCTAssertNotNil(fixture.store.thumbnailURLs[image.id])
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/small/preview", "/api/v4/files/small/thumbnail"])
    }

    func testNotificationsAndFilteredResultsNeverTriggerFullPDFDownload() async throws {
        let fixture = try fixture()
        let found = try await fixture.store.search("detector")
        let file = try XCTUnwrap(found.first?.file)
        await fixture.store.prepare(file, allowOriginal: false)
        _ = await fixture.store.notificationImage(for: file)
        XCTAssertFalse(fixture.network.requests.withLock { $0.contains("/api/v4/files/figure") })
        XCTAssertNil(fixture.store.localFiles[file.id])
    }

    func testOpenPromotesInFlightPreviewAndRetainsSharedOriginal() async throws {
        let fixture = try fixture(holdOriginal: true)
        let preview = Task { await fixture.store.prepare(fixture.pdf) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !fixture.network.requests.withLock({ $0.contains("/api/v4/files/figure") }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(fixture.network.requests.withLock { $0.contains("/api/v4/files/figure") })
        let release = Task {
            try await Task.sleep(for: .milliseconds(100))
            fixture.network.releaseOriginal.signal()
        }
        let lease = try await fixture.store.acquireOriginal(fixture.pdf)
        try await release.value
        await preview.value
        XCTAssertEqual(try Data(contentsOf: lease.url), fixture.network.pdf)
        XCTAssertEqual(fixture.store.localFiles[fixture.pdf.id], lease.url)
        XCTAssertNotNil(fixture.store.thumbnailURLs[fixture.pdf.id])
        XCTAssertEqual(fixture.network.requests.withLock { $0.filter { $0 == "/api/v4/files/figure" }.count }, 1)
        lease.release()
    }
}

private final class PreviewProtocol: URLProtocol {
    final class Server: Sendable {
        let pdf: Data
        let holdOriginal: Bool
        let releaseOriginal = DispatchSemaphore(value: 0)
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        init(pdf: Data, holdOriginal: Bool) { self.pdf = pdf; self.holdOriginal = holdOriginal }
    }

    static let servers = OSAllocatedUnfairLock(initialState: [String: Server]())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host, let server = Self.servers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        server.requests.withLock { $0.append(url.path) }
        let data: Data
        let status: Int
        let type: String
        switch url.path {
        case "/api/v4/files/figure":
            if server.holdOriginal, server.releaseOriginal.wait(timeout: .now() + 5) == .timedOut {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            (data, status, type) = (server.pdf, 200, "application/pdf")
        case "/api/v4/files/image/thumbnail", "/api/v4/files/image/preview", "/api/v4/files/small/thumbnail":
            let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
            (data, status, type) = (Data(base64Encoded: png)!, 200, "image/png")
        case "/api/v4/files/figure/thumbnail", "/api/v4/files/small/preview":
            (data, status, type) = (Data(), 404, "application/json")
        case "/api/v4/files/search":
            let files = #"{"order":["figure"],"file_infos":{"figure":{"id":"figure","name":"Detector.pdf","size":2048,"mime_type":"application/pdf","extension":"pdf"}}}"#
            (data, status, type) = (Data(files.utf8), 200, "application/json")
        default:
            XCTFail("Unexpected attachment request " + url.path)
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": type, "Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
