import Foundation
import XCTest
@testable import MFlowCore

final class InboxAPITests: XCTestCase {
    func testFollowLevelsRoundTripWithoutDiscardingOtherPreferences() {
        let original = ["desktop": "default", "push": "all", "email": "mention", "other_setting": "x"]
        XCTAssertEqual(FollowLevel(notifications: original, globalDesktop: "all"), .everything)
        XCTAssertEqual(FollowLevel(notifications: original, globalDesktop: nil), .mentions)
        for level in FollowLevel.allCases {
            let updated = level.applying(to: original)
            XCTAssertEqual(FollowLevel(notifications: updated, globalDesktop: nil), level)
            XCTAssertEqual(updated["push"], level == .muted ? "none" : "all")
            XCTAssertEqual(updated["email"], "mention")
            XCTAssertEqual(updated["other_setting"], "x")
            XCTAssertEqual(updated["channel_auto_follow_threads"], level == .everything ? "on" : "off")
        }
    }

    func testPaginatedUnreadBoundaryAndThreadContents() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxAPIFixture.self]
        let client = try MattermostClient(server: URL(string: "https://example.invalid")!, token: "fixture", configuration: config)
        let members = try await client.memberships(userID: "user")
        XCTAssertEqual(members.count, 201)
        let posts = try await client.unreadPosts(userID: "user", channelID: "channel", since: Date(timeIntervalSince1970: 2), collapsed: false)
        XCTAssertEqual(posts.map(\.id), ["p3", "p4", "p5"])
        let thread = try await client.thread("root")
        XCTAssertEqual(thread.count, 102)
        XCTAssertEqual(thread.first?.id, "root")
        XCTAssertEqual(thread.last?.id, "reply102")
        try await client.markThreadUnread("root", teamID: "team", userID: "user", from: "p4")
        try await client.markThreadRead("root", teamID: "team", userID: "user", through: Date(timeIntervalSince1970: 4))
        try await client.updateFollowLevel(FollowLevel.quiet.applying(to: [:]), in: "channel", userID: "user")
    }
}

private final class InboxAPIFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        var json: Any = ["status": "OK"]
        switch url.path {
        case "/api/v4/users/user/channel_members":
            XCTAssertEqual(query["per_page"], "200")
            XCTAssertTrue(["0", "1"].contains(query["page"]))
            let numbers = query["page"] == "0" ? 1...200 : 201...201
            json = numbers.map { ["channel_id": "c" + String($0), "last_viewed_at": 1000, "msg_count": 0,
                                    "mention_count": 0, "notify_props": [:]] as [String: Any] }
        case "/api/v4/users/user/channels/channel/posts/unread":
            XCTAssertEqual(query["collapsedThreads"], "false")
            XCTAssertEqual(query["limit_after"], "100")
            json = page([post("p2", time: 2), post("p3", time: 3), post("p4", time: 4)], next: "p5")
        case "/api/v4/channels/channel/posts":
            XCTAssertEqual(query["after"], "p4")
            json = page([post("p4", time: 4), post("p5", time: 5)])
        case "/api/v4/posts/root/thread":
            XCTAssertEqual(query["direction"], "down")
            if let anchor = query["fromPost"] {
                XCTAssertEqual(anchor, "reply100")
                XCTAssertEqual(query["fromCreateAt"], "100000")
                json = page((100...102).map { post("reply" + String($0), time: $0, root: "root") })
            } else {
                json = page([post("root", time: 1)] + (2...100).map { post("reply" + String($0), time: $0, root: "root") })
            }
        case "/api/v4/users/user/teams/team/threads/root/set_unread/p4": XCTAssertEqual(request.httpMethod, "POST")
        case "/api/v4/users/user/teams/team/threads/root/read/4000",
             "/api/v4/channels/channel/members/user/notify_props": XCTAssertEqual(request.httpMethod, "PUT")
        default: XCTFail("Unexpected request: " + url.path)
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }
    private func post(_ id: String, time: Int, root: String = "") -> [String: Any] {
        ["id": id, "channel_id": "channel", "user_id": "other", "create_at": time * 1000, "root_id": root, "message": id]
    }
    private func page(_ posts: [[String: Any]], next: String = "") -> [String: Any] {
        let ids = posts.map { $0["id"] as! String }
        return ["order": Array(ids.reversed()), "posts": Dictionary(uniqueKeysWithValues: zip(ids, posts)), "next_post_id": next]
    }
}
