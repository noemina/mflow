import Foundation
import os
import XCTest
@testable import MFlow
@testable import MFlowCore

final class ChatStoreTests: XCTestCase {
    private func client(steps: [Step]) throws -> MattermostClient {
        let host = UUID().uuidString.lowercased() + ".invalid"
        ChatFixture.scenarios.withLock { $0[host] = steps }
        addTeardownBlock {
            let remaining = ChatFixture.scenarios.withLock { $0.removeValue(forKey: host) }
            XCTAssertEqual(remaining?.count, 0, "The expected requests did not all arrive")
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChatFixture.self]
        return try MattermostClient(server: URL(string: "https://" + host)!,
                                    token: "fixture", configuration: config)
    }

    @MainActor
    func testBrowseSendReceiveAndExpire() async throws {
        let store = ChatStore()
        let me = ["id": "me", "username": "sam"]
        let peer = ["id": "peer", "username": "alex"]
        let initial = post("p1", by: "peer", text: "First message", time: 1)
        let mine = post("p2", by: "me", text: "My reply", time: 2)
        let reply = post("p3", by: "peer", text: "Received", time: 3)

        let client = try client(steps: [
            Step("GET", "users/me", me),
            Step("GET", "users/me/channels", [group("c1", time: 2), group("c2", time: 1)]),
            Step("GET", "channels/c1/posts", page([initial])),
            Step("POST", "users/ids", [peer]),
            Step("POST", "posts", ["message": "Unavailable"], status: 503),
            Step("POST", "posts", mine, status: 201),
            Step("GET", "channels/c1/posts", page([reply, mine, initial])),
            Step("GET", "channels/c1/posts", ["message": "Expired"], status: 401),
        ])
        try await store.connect(client)
        await store.reloadChannels()
        XCTAssertEqual(store.selectedID, "c1")
        await store.reloadPosts()
        XCTAssertEqual(store.posts.map(\.message), ["First message"])
        XCTAssertEqual(store.users["peer"]?.displayName, "alex")

        store.draft = "My reply"
        store.select("c2")
        XCTAssertEqual(store.draft, "")
        store.draft = "A different conversation"
        store.select("c1")
        XCTAssertEqual(store.draft, "My reply")
        await store.send()
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.draft, "My reply")
        await store.send()
        XCTAssertEqual(store.draft, "")
        XCTAssertEqual(store.posts.map(\.id), ["p2"])

        await store.reloadPosts()
        XCTAssertEqual(store.posts.map(\.id), ["p1", "p2", "p3"])
        XCTAssertEqual(store.posts.last?.message, "Received")
        await store.reloadPosts()
        XCTAssertNil(store.user)
        XCTAssertTrue(store.channels.isEmpty)
        XCTAssertTrue(store.posts.isEmpty)
        XCTAssertNotNil(store.errorMessage)
    }

    @MainActor
    func testPollingPreservesPagedHistoryAndResetsAfterAGap() async throws {
        let store = ChatStore()
        let first = post("p1", by: "me", text: "First", time: 1)
        let second = post("p2", by: "me", text: "Second", time: 2)
        let third = post("p3", by: "me", text: "Third", time: 3)
        let edited = post("p3", by: "me", text: "Edited", time: 3)
        let newest = post("p5", by: "me", text: "After a gap", time: 5)
        let client = try client(steps: [
            Step("GET", "users/me", ["id": "me", "username": "sam"]),
            Step("GET", "users/me/channels", [group("c1", time: 1)]),
            Step("GET", "channels/c1/posts", page([third, second], previous: "p1")),
            Step("GET", "channels/c1/posts", page([first])),
            Step("GET", "channels/c1/posts", page([edited, second], previous: "p1")),
            Step("GET", "channels/c1/posts", page([newest], previous: "p4")),
        ])
        try await store.connect(client)
        await store.refresh()
        XCTAssertTrue(store.canLoadOlder)
        await store.loadOlder()
        XCTAssertEqual(store.posts.map(\.id), ["p1", "p2", "p3"])
        XCTAssertFalse(store.canLoadOlder)
        await store.reloadPosts()
        XCTAssertEqual(store.posts.map(\.message), ["First", "Second", "Edited"])
        XCTAssertFalse(store.canLoadOlder)
        await store.reloadPosts()
        XCTAssertEqual(store.posts.map(\.id), ["p5"])
        XCTAssertTrue(store.canLoadOlder)
    }

    private func group(_ id: String, time: Int) -> [String: Any] {
        ["id": id, "team_id": "", "name": id, "display_name": id, "type": "G", "last_post_at": time]
    }

    private func post(_ id: String, by author: String, text: String, time: Int) -> [String: Any] {
        ["id": id, "channel_id": "c1", "user_id": author, "message": text, "create_at": time]
    }

    private func page(_ posts: [[String: Any]], previous: String = "") -> [String: Any] {
        let ids = posts.map { $0["id"] as! String }
        return ["order": ids, "posts": Dictionary(uniqueKeysWithValues: zip(ids, posts)), "prev_post_id": previous]
    }
}

private struct Step: Sendable {
    let method: String
    let path: String
    let body: Data
    let status: Int

    init(_ method: String, _ path: String, _ json: Any, status: Int = 200) throws {
        self.method = method
        self.path = "/api/v4/" + path
        self.body = try JSONSerialization.data(withJSONObject: json)
        self.status = status
    }
}

private final class ChatFixture: URLProtocol {
    static let scenarios = OSAllocatedUnfairLock(initialState: [String: [Step]]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let host = request.url?.host
        let step: Step? = Self.scenarios.withLock { scenarios in
            guard let host, scenarios[host]?.isEmpty == false else { return nil }
            return scenarios[host]?.removeFirst()
        }
        guard let step, let url = request.url else {
            XCTFail("Unexpected request")
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        XCTAssertEqual(request.httpMethod, step.method)
        XCTAssertEqual(url.path, step.path)
        let response = HTTPURLResponse(url: url, statusCode: step.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: step.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
