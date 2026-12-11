import Foundation
import XCTest
@testable import MFlowCore

final class ChannelActionTests: XCTestCase {
    private func client() throws -> MattermostClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChannelActionFixture.self]
        return try MattermostClient(server: URL(string: "https://fixture.invalid")!, token: "fixture", configuration: configuration)
    }

    func testJumpCombinesOrderedPageWindowsAndChecksChannel() async throws {
        let client = try client()
        let posts = try await client.context(around: "anchor", in: "tracking")
        XCTAssertEqual(posts.map(\.id), ["older", "anchor", "newer"])
        do {
            _ = try await client.context(around: "anchor", in: "different")
            XCTFail("A message in another channel should not become the jump target")
        } catch let err as MattermostError {
            guard case .invalidResponse = err else { return XCTFail("Unexpected error \(err)") }
        }
    }

    func testPreferenceAndReactionEndpoints() async throws {
        let client = try client()
        let saved = try await client.savedPostIDs(userID: "reader")
        XCTAssertEqual(saved, ["anchor"])
        try await client.setSaved(false, postID: "anchor", userID: "reader")
        try await client.setSaved(true, postID: "anchor", userID: "reader")
        try await client.react("+1", add: false, postID: "anchor", userID: "reader")
        try await client.react("raised_hands", add: true, postID: "anchor", userID: "reader")
    }
}

private final class ChannelActionFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "fixture.invalid")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            let payload: Any
            switch (request.httpMethod, url.path) {
            case ("GET", "/api/v4/posts/anchor"):
                payload = post("anchor", created: 22)
            case ("GET", "/api/v4/channels/tracking/posts"):
                let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                XCTAssertTrue(query.contains(.init(name: "per_page", value: "30")))
                if query.contains(.init(name: "before", value: "anchor")) {
                    payload = ["order": ["older", "anchor", "deleted"], "posts": [
                        "older": post("older", created: 11), "anchor": post("anchor", created: 22),
                        "unlisted": post("unlisted", created: 3), "deleted": post("deleted", created: 20, deleted: 99)]]
                } else {
                    XCTAssertTrue(query.contains(.init(name: "after", value: "anchor")))
                    payload = ["order": ["cross", "newer"], "posts": ["newer": post("newer", created: 33), "cross": post("cross", channel: "elsewhere", created: 44)]]
                }
            case ("GET", "/api/v4/users/reader/preferences"):
                payload = [["name": "anchor", "value": "true", "category": "flagged_post"],
                           ["name": "different", "value": "true", "category": "display_settings"],
                           ["name": "notflagged", "value": "false", "category": "flagged_post"]]
            case ("PUT", "/api/v4/users/reader/preferences"), ("POST", "/api/v4/users/reader/preferences/delete"):
                XCTAssertEqual(try JSONDecoder().decode([[String: String]].self, from: body()),
                               [["user_id": "reader", "name": "anchor", "value": "true", "category": "flagged_post"]])
                payload = ["status": "OK"]
            case ("POST", "/api/v4/reactions"):
                XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body()),
                               ["user_id": "reader", "post_id": "anchor", "emoji_name": "raised_hands"])
                payload = ["status": "OK"]
            case ("DELETE", "/api/v4/users/reader/posts/anchor/reactions/+1"):
                payload = ["status": "OK"]
            default:
                throw NSError(domain: "ChannelActionFixture", code: 404, userInfo: [NSLocalizedDescriptionKey: "Unexpected fixture request \(url.path)"])
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: payload))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    private func body() throws -> Data {
        if let body = request.httpBody { return body }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open(); defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var bytes = Data()
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw URLError(.cannotDecodeContentData) }
            if count == 0 { return bytes }
            bytes.append(contentsOf: buffer.prefix(count))
        }
    }
    private func post(_ id: String, channel: String = "tracking", created: Int, deleted: Int = 0) -> [String: Any] {
        ["id": id, "channel_id": channel, "user_id": "alex", "message": id, "create_at": created, "delete_at": deleted]
    }
}
