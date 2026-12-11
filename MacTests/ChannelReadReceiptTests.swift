import AppKit
import os
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

@MainActor
final class ChannelReadReceiptTests: XCTestCase {
    func testIncomingPostsAreReadOnlyWhenFollowingTheActiveChannel() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { ReadReceiptTransport.states.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReadReceiptTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let user = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"sam"}"#.utf8))
        func channelAt(_ count: Int) throws -> MMChannel {
            let json: [String: Any] = ["id": "science", "team_id": "lab", "name": "science", "display_name": "Science",
                                       "type": "O", "last_post_at": count * 1000, "total_msg_count": count]
            return try decoder.decode(MMChannel.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let channel = try channelAt(1)
        let store = ChatStore()
        store.apply(WorkspaceSnapshot(user: user, channels: [channel]), client: client)
        await store.inbox.refresh(client: client, user: user, channels: [channel])
        store.select(channel.id)
        await store.reloadPosts()
        XCTAssertNil(store.inbox.errorMessage)
        XCTAssertEqual(store.inbox.unread(in: channel), 0)

        let activity = ReceiptTestActivity()
        let content = ReceiptTestWindow(store: store, channel: channel, activity: activity)
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(.init(width: 640, height: 540))
        window.orderFront(nil)
        func bodyY(_ number: Int) -> CGFloat? {
            guard let content = window.contentView else { return nil }
            content.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let label = "Post \(number)"
            func locate(_ view: NSView) -> NSView? {
                guard !view.isHidden else { return nil }
                let value = view.accessibilityValue()
                if value as? String == label || (value as? NSAttributedString)?.string == label { return view }
                return view.subviews.lazy.compactMap(locate).first
            }
            guard let row = locate(content) else { return nil }
            return row.convert(row.bounds, to: content).midY
        }
        func rowSpacing(before number: Int) -> CGFloat? {
            guard let prior = bodyY(number - 1), let next = bodyY(number) else { return nil }
            return abs(prior - next)
        }
        func wait(_ message: String, line: UInt = #line, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(condition(), message, line: line)
        }
        func deliver(_ number: Int) async throws -> MMPost {
            let post = ReadReceiptTransport.post(number)
            let data = try JSONSerialization.data(withJSONObject: post)
            let event = try JSONSerialization.data(withJSONObject: [
                "event": "posted", "data": ["post": String(decoding: data, as: UTF8.self)], "broadcast": ["channel_id": channel.id]
            ])
            ReadReceiptTransport.states.withLock { $0[host, default: .init()].latest = number }
            await store.receive(try decoder.decode(MMLiveEvent.self, from: event))
            return try decoder.decode(MMPost.self, from: data)
        }
        func receipts() -> [Int] { ReadReceiptTransport.states.withLock { $0[host]?.receipts ?? [] } }
        try await wait("The transcript must be visible in the foreground window") {
            activity.presented == .foreground && rowSpacing(before: 1) != nil
        }
        // The posts alternate authors. With identical one-line bodies their spacing differs
        // only when the transcript inserts an unread divider between them.
        let normalSpacing = try XCTUnwrap(rowSpacing(before: 1))
        let dividerHeight = NSHostingView(rootView: UnreadMessagesDivider()).fittingSize.height
        func hasDivider(before number: Int) -> Bool {
            guard let gap = rowSpacing(before: number) else { return false }
            return gap >= normalSpacing + dividerHeight - 3
        }
        // The membership counters are still caught up. The live event alone must trigger the receipt.
        _ = try await deliver(2)
        try await wait("New post appears in the active window") { rowSpacing(before: 2) != nil }
        XCTAssertEqual(try XCTUnwrap(rowSpacing(before: 2)), normalSpacing, accuracy: 3,
                       "A post read as it arrives should not add an unread divider")
        try await wait("Viewing a live post at the bottom confirms the read receipt and advances the cursor") {
            receipts() == [2] && store.inbox.memberships[channel.id]?.lastViewedAt == Date(timeIntervalSince1970: 2)
        }

        activity.focus = .anotherWindow
        try await wait("The transcript receives the background window state") { activity.presented == .anotherWindow }
        _ = try await deliver(3)
        try await wait("The background transcript retains its unread boundary") { hasDivider(before: 3) }
        try await Task.sleep(for: .milliseconds(780))
        XCTAssertEqual(receipts(), [2], "Visible background windows must not mark incoming messages read")

        await store.inbox.refresh(client: client, user: user, channels: [try channelAt(3)])
        XCTAssertEqual(store.inbox.unread(in: channel), 1)
        activity.focus = .foreground
        try await wait("Returning to the unread messages clears the channel badge") {
            receipts() == [2, 3] && store.inbox.unread(in: channel) == 0
        }

        activity.focus = .inactiveApp
        try await wait("The transcript receives the inactive application state") { activity.presented == .inactiveApp }
        let held = try await deliver(4)
        try await wait("Messages arriving while the app is inactive show a divider") { hasDivider(before: 4) }
        try await Task.sleep(for: .milliseconds(780))
        XCTAssertEqual(receipts(), [2, 3], "The inactive app must not send a receipt even if the window retained key appearance")
        await store.inbox.keepUnread(InboxItem(channel: channel, kind: .following, posts: [held], root: nil, omittedCount: 0))
        XCTAssertTrue(store.inbox.snapshot.keptUnread?.contains(channel.id) == true)
        activity.focus = .foreground
        try await wait("Original window regains keyboard focus") { activity.presented == .foreground }
        _ = try await deliver(5)
        try await wait("Explicitly kept unread messages keep their divider in front") { bodyY(5) != nil && hasDivider(before: 4) }
        try await Task.sleep(for: .milliseconds(780))
        XCTAssertEqual(receipts(), [2, 3])
        XCTAssertTrue(store.inbox.snapshot.keptUnread?.contains(channel.id) == true)
    }
}

@MainActor @Observable
private final class ReceiptTestActivity {
    enum Focus { case foreground, anotherWindow, inactiveApp }
    var focus = Focus.foreground
    @ObservationIgnored var presented: Focus?
}

/// The macOS test process can itself be in the background. Inject the system states at the
/// host boundary while leaving scroll visibility, live events, and read receipts on their real paths.
private struct ReceiptTestWindow: View {
    let store: ChatStore
    let channel: MMChannel
    let activity: ReceiptTestActivity
    var body: some View {
        ChannelScreen(store: store, channel: channel, independent: false)
            .environment(\.accessibilityEnabled, true)
            .environment(\.controlActiveState, activity.focus == .anotherWindow ? .inactive : .key)
            .environment(\.scenePhase, activity.focus == .inactiveApp ? .inactive : .active)
            .onChange(of: activity.focus, initial: true) { _, focus in activity.presented = focus }
    }
}

private final class ReadReceiptTransport: URLProtocol {
    struct State { var latest = 1; var receipts: [Int] = [] }
    static let states = OSAllocatedUnfairLock(initialState: [String: State]())
    static func post(_ number: Int) -> [String: Any] {
        ["id": "post\(number)", "user_id": number.isMultiple(of: 2) ? "peer" : "other", "channel_id": "science", "create_at": max(500, number * 1000), "message": "Post \(number)"]
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let host = url.host!
        let json: Any
        switch url.path {
        case "/api/v4/users/me/channel_members":
            let viewed = Self.states.withLock { $0[host]?.receipts.last ?? 1 }
            json = [["channel_id": "science", "last_viewed_at": viewed * 1000, "msg_count": viewed, "mention_count": 0, "notify_props": ["desktop": "all"]]]
        case "/api/v4/users/me/preferences": json = []
        case "/api/v4/users/me/teams/lab/threads": json = ["threads": []]
        case "/api/v4/channels/science/stats": json = ["member_count": 2]
        case "/api/v4/channels/science/posts":
            json = ["order": ["post0", "post1"], "posts": ["post0": Self.post(0), "post1": Self.post(1)]]
        case "/api/v4/users/ids": json = [["id": "peer", "username": "martha"], ["id": "other", "username": "nina"]]
        case "/api/v4/users/me/channels/science/posts/unread":
            json = ["order": ["post3"], "posts": ["post3": Self.post(3)]]
        case "/api/v4/users/me/posts/post4/set_unread": json = ["status": "OK"]
        case "/api/v4/channels/members/me/view":
            guard let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream else {
                XCTFail("Missing view-channel request body"); return
            }
            stream.open()
            defer { stream.close() }
            let body = try? JSONSerialization.jsonObject(with: stream) as? [String: Any]
            XCTAssertEqual(body?["channel_id"] as? String, "science")
            let latest = Self.states.withLock {
                let latest = $0[host, default: .init()].latest
                $0[host, default: .init()].receipts.append(latest)
                return latest
            }
            json = ["last_viewed_at_times": ["science": latest * 1000]]
        default: XCTFail("Unexpected request to " + url.path); json = [:]
        }
        let result = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: result, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }
}
