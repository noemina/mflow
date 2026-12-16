import AppKit
import os
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

@MainActor
final class ChannelReadReceiptTests: XCTestCase {
    func testInlineThreadRequiresContinuousForegroundVisibilityOfLatestReply() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        ReadReceiptTransport.states.withLock { $0[host] = .init(latest: 3, replies: true) }
        defer { ReadReceiptTransport.states.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReadReceiptTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let user: MMUser = try PresentationFixture.decode(["id": "me", "username": "sam"])
        let channel: MMChannel = try PresentationFixture.decode(["id": "science", "team_id": "lab", "name": "science",
            "display_name": "Science", "type": "O", "last_post_at": 3000, "total_msg_count": 1])
        let store = ChatStore()
        store.apply(WorkspaceSnapshot(user: user, channels: [channel]), client: client)
        await store.inbox.refresh(client: client, user: user, channels: [channel])
        store.select(channel.id)
        await store.reloadPosts()
        var snapshot = store.inbox.snapshot
        snapshot.memberships["science"]?.lastViewedAt = Date(timeIntervalSince1970: 3)
        snapshot.threads["post1"] = try PresentationFixture.decode(["id": "post1", "post": ReadReceiptTransport.post(1),
            "last_viewed_at": 1000, "last_reply_at": 3000, "unread_replies": 2])
        snapshot.threadTeams["post1"] = "lab"
        store.inbox.restore(snapshot)
        let original = store.inbox.settings
        defer { store.inbox.settings = original }
        store.inbox.settings[expandThreads: channel.id] = false
        let activity = ReceiptTestActivity()
        let content = ReceiptTestWindow(store: store, channel: channel, activity: activity)
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(.init(width: 640, height: 540))
        window.orderFront(nil)
        func receipts() -> [String] { ReadReceiptTransport.states.withLock { $0[host]?.threadReceipts ?? [] } }
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertTrue(receipts().isEmpty, "A collapsed summary cannot read a thread")
        store.inbox.settings[expandThreads: channel.id] = true
        try await Task.sleep(for: .milliseconds(250))
        activity.focus = .anotherWindow
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertTrue(receipts().isEmpty, "Losing focus must cancel the pending receipt")
        activity.focus = .foreground
        try await Task.sleep(for: .milliseconds(250))
        store.inbox.settings[expandThreads: channel.id] = false
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertTrue(receipts().isEmpty, "Collapsing must cancel the pending receipt")
        store.inbox.settings[expandThreads: channel.id] = true
        try await Task.sleep(for: .milliseconds(250))
        func transcript(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView is NSTableView { return scroll }
            return view.subviews.lazy.compactMap { transcript(in: $0) }.first
        }
        let scroll = try XCTUnwrap(transcript(in: XCTUnwrap(window.contentView)))
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        XCTAssertGreaterThan(table.bounds.height, scroll.contentSize.height)
        let reply = try XCTUnwrap((1..<table.numberOfRows).first { table.rect(ofRow: $0).height > scroll.contentSize.height })
        let dividerHeight = NSHostingView(rootView: UnreadMessagesDivider()).fittingSize.height
        XCTAssertEqual(table.rect(ofRow: reply - 1).height, dividerHeight, accuracy: 1,
                       "The divider belongs immediately before the first unread inline reply")
        table.scrollRowToVisible(0)
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertTrue(receipts().isEmpty, "Seeing only an older reply must not clear the thread")
        table.scrollRowToVisible(table.numberOfRows - 1)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(receipts().isEmpty, "Returning to the latest reply must start a fresh delay")
        let deadline = ContinuousClock.now + .seconds(3)
        while store.inbox.unreadThreadReplies(in: channel) > 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(receipts(), ["3000"])
        XCTAssertEqual(store.inbox.unreadThreadReplies(in: channel), 0)
        XCTAssertEqual(table.rect(ofRow: reply - 1).height, dividerHeight, accuracy: 1,
                       "The opening divider stays put when the thread receipt clears the badge")
    }

    func testWarmReturnRefreshesTheLatestPageAndOnlyReadsAfterReturning() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        ReadReceiptTransport.states.withLock { $0[host] = .init(reviewRead: true) }
        defer { ReadReceiptTransport.states.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReadReceiptTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let user: MMUser = try PresentationFixture.decode(["id": "me", "username": "sam"])
        let channels: [MMChannel] = try PresentationFixture.decode(["science", "review"].map { id in
            ["id": id, "team_id": "lab", "name": id, "display_name": id, "type": "O",
             "last_post_at": 1000, "total_msg_count": 1] as [String: Any]
        })
        let posts: [MMPost] = try PresentationFixture.decode([ReadReceiptTransport.post(0), ReadReceiptTransport.post(1)])
        let store = ChatStore()
        store.apply(WorkspaceSnapshot(user: user, channels: channels, history: ["science": posts]), client: client)
        await store.inbox.refresh(client: client, user: user, channels: channels)
        let workspace = ReloadingWorkspace(store: store)
            .environment(\.accessibilityEnabled, true)
            .environment(\.controlActiveState, .key)
            .environment(\.scenePhase, .active)
        let window = NSWindow(contentViewController: NSHostingController(rootView: workspace))
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 1000, height: 540))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func wait(line: UInt = #line, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(condition(), line: line)
        }
        func receipts() -> [String] { ReadReceiptTransport.states.withLock { $0[host]?.channelReceipts ?? [] } }
        func message(_ label: String, in view: NSView) -> NSView? {
            guard !view.isHiddenOrHasHiddenAncestor, !view.visibleRect.isEmpty else { return nil }
            let value = view.accessibilityValue()
            if value as? String == label || (value as? NSAttributedString)?.string == label { return view }
            return view.subviews.lazy.compactMap { message(label, in: $0) }.first
        }
        let content = try XCTUnwrap(window.contentView)
        store.select("science")
        try await wait { store.hasLoadedTimeline && message("Post 1", in: content) != nil }
        let first = try XCTUnwrap(message("Post 1", in: content))
        store.select("review")
        try await wait { store.hasLoadedTimeline && message("Review this result", in: content) != nil }

        // The server has a new message in Science. Only the next latest-page request will reveal it.
        ReadReceiptTransport.states.withLock { $0[host]?.latest = 2 }
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertEqual(receipts(), [])
        store.select("science")
        try await wait { store.hasLoadedTimeline && message("Post 2", in: content) != nil }
        XCTAssertTrue(message("Post 1", in: content) === first)
        // The transport records the request before the client applies its response.
        try await wait {
            receipts() == ["science"] && store.inbox.memberships["science"]?.lastViewedAt == Date(timeIntervalSince1970: 2)
        }
    }

    func testMarkingAnOpenChannelUnreadSurvivesDepartureAndClearsOnReturn() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        ReadReceiptTransport.states.withLock { $0[host] = .init(reviewRead: false) }
        defer { ReadReceiptTransport.states.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReadReceiptTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let user = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"sam"}"#.utf8))
        let channels = try decoder.decode([MMChannel].self, from: Data(#"""
            [{"id":"science","team_id":"lab","name":"science","display_name":"Science","type":"O","last_post_at":1000,"total_msg_count":1},
             {"id":"review","team_id":"lab","name":"review","display_name":"Review","type":"O","last_post_at":1000,"total_msg_count":1}]
            """#.utf8))
        let science = channels[0], review = channels[1]
        let store = ChatStore()
        store.apply(WorkspaceSnapshot(user: user, channels: channels), client: client)
        await store.inbox.refresh(client: client, user: user, channels: channels)
        store.navigate(.channel(science.id))
        await store.reloadPosts()
        let workspace = ConversationView(store: store)
            .environment(\.accessibilityEnabled, true)
            .environment(\.controlActiveState, .key)
            .environment(\.scenePhase, .active)
        let window = NSWindow(contentViewController: NSHostingController(rootView: workspace))
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 1000, height: 540))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func wait(_ message: String, line: UInt = #line, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(condition(), message, line: line)
        }
        func channelReceipts() -> [String] { ReadReceiptTransport.states.withLock { $0[host]?.channelReceipts ?? [] } }
        func transcriptContains(_ text: String, in view: NSView) -> Bool {
            guard !view.isHidden else { return false }
            let value = view.accessibilityValue()
            if value as? String == text || (value as? NSAttributedString)?.string == text { return true }
            return view.subviews.contains { transcriptContains(text, in: $0) }
        }
        let content = try XCTUnwrap(window.contentView)
        try await wait("Science is on screen before choosing Mark Unread from Here") {
            store.hasLoadedTimeline && transcriptContains("Post 1", in: content)
        }
        let post = try XCTUnwrap(store.posts.last)
        try await store.inbox.markUnread(in: science, from: post)
        XCTAssertGreaterThan(store.inbox.unread(in: science), 0)
        store.navigate(.channel(review.id))
        await store.reloadPosts()
        try await wait("Viewing Review sends its own read receipt") { channelReceipts().contains(review.id) }

        // The membership endpoint still reports Science as caught up. An ordinary
        // background refresh cannot consume the mark while the reader is in Review.
        await store.inbox.refresh(client: client, user: user, channels: channels)
        XCTAssertEqual(store.inbox.memberships[science.id]?.unread(in: science, collapsed: false), 0)
        XCTAssertGreaterThan(store.inbox.unread(in: science), 0)
        XCTAssertEqual(channelReceipts(), [review.id])

        store.navigate(.channel(science.id))
        await store.reloadPosts()
        try await wait("Returning to Science clears its mark and sends a single read receipt") {
            channelReceipts() == [review.id, science.id] && store.inbox.unread(in: science) == 0
        }
        XCTAssertFalse(store.inbox.snapshot.keptUnread?.contains(science.id) == true)
    }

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
        activity.focus = .foreground
        try await wait("Original window regains keyboard focus") { activity.presented == .foreground }
        await store.inbox.keepUnread(InboxItem(channel: channel, kind: .following, posts: [held], root: nil, omittedCount: 0))
        XCTAssertTrue(store.inbox.snapshot.keptUnread?.contains(channel.id) == true)
        _ = try await deliver(5)
        try await wait("Explicitly kept unread messages keep their divider in front") { bodyY(5) != nil && hasDivider(before: 4) }
        try await Task.sleep(for: .milliseconds(780))
        XCTAssertEqual(receipts(), [2, 3])
        XCTAssertTrue(store.inbox.snapshot.keptUnread?.contains(channel.id) == true)

        activity.focus = .inactiveApp
        try await wait("The original view is inactive") { activity.presented == .inactiveApp }
        window.contentViewController = NSHostingController(rootView: ReceiptTestWindow(store: store, channel: channel, activity: activity))
        window.setContentSize(.init(width: 640, height: 540))
        try await wait("Reopened transcript displays the latest post") { bodyY(5) != nil }
        try await Task.sleep(for: .milliseconds(780))
        XCTAssertEqual(receipts(), [2, 3], "Opening a background view must preserve the manual mark")
        activity.focus = .foreground
        try await wait("Viewing the marked conversation on a new visit clears its unread state") {
            receipts() == [2, 3, 5] && store.inbox.memberships[channel.id]?.lastViewedAt == Date(timeIntervalSince1970: 5) &&
                store.inbox.snapshot.keptUnread?.contains(channel.id) != true && store.inbox.unread(in: channel) == 0
        }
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

private struct ReloadingWorkspace: View {
    let store: ChatStore

    var body: some View {
        ConversationView(store: store)
            .task(id: store.selectionVersion) { await store.reloadPosts() }
    }
}

private final class ReadReceiptTransport: URLProtocol {
    struct State {
        var latest = 1
        var replies = false
        var threadReceipts: [String] = []
        var receipts: [Int] = []
        var reviewRead: Bool? = nil
        var channelReceipts: [String] = []
    }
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
            let state = Self.states.withLock { $0[host] }
            let viewed = state?.receipts.last ?? 1
            var members: [[String: Any]] = [["channel_id": "science", "last_viewed_at": viewed * 1000, "msg_count": viewed,
                                             "mention_count": 0, "notify_props": ["desktop": "all"]]]
            if let read = state?.reviewRead {
                members.append(["channel_id": "review", "last_viewed_at": read ? 1000 : 0, "msg_count": read ? 1 : 0,
                                "mention_count": 0, "notify_props": ["desktop": "mention"]])
            }
            json = members
        case "/api/v4/users/me/teams": json = [["id": "lab", "display_name": "Lab"]]
        case "/api/v4/users/me/teams/lab/channels/categories": json = ["categories": [["type": "favorites", "channel_ids": ["science"]] as [String: Any]]]
        case "/api/v4/users/me/preferences": json = []
        case "/api/v4/users/me/teams/lab/threads": json = ["threads": []]
        case "/api/v4/channels/science/stats", "/api/v4/channels/review/stats": json = ["member_count": 2]
        case "/api/v4/channels/review/posts", "/api/v4/users/me/channels/review/posts/unread":
            json = ["order": ["review1"], "posts": ["review1": ["id": "review1", "user_id": "peer", "channel_id": "review",
                                                                  "create_at": 1000, "message": "Review this result"]]]
        case "/api/v4/channels/science/posts":
            let state = Self.states.withLock { $0[host] }
            let latest = state?.latest ?? 1
            let ids = (0...latest).map { "post\($0)" }
            json = ["order": Array(ids.reversed()), "posts": Dictionary(uniqueKeysWithValues: zip(ids, (0...latest).map { number in
                var post = Self.post(number)
                if state?.replies == true, number > 1 {
                    post["root_id"] = "post1"
                    if number == 2 { post["message"] = String(repeating: "Long reply\n", count: 50) }
                }
                return post
            }))]
        case let path where path.hasPrefix("/api/v4/users/me/teams/lab/threads/post1/read/"):
            Self.states.withLock { $0[host]?.threadReceipts.append(url.lastPathComponent) }
            json = ["status": "OK"]
        case "/api/v4/users/status/ids": json = [["user_id": "me", "status": "online"]]
        case "/api/v4/users/ids": json = [["id": "peer", "username": "martha"], ["id": "other", "username": "nina"]]
        case "/api/v4/users/me/channels/science/posts/unread":
            json = ["order": ["post3"], "posts": ["post3": Self.post(3)]]
        case "/api/v4/users/me/posts/post1/set_unread", "/api/v4/users/me/posts/post4/set_unread": json = ["status": "OK"]
        case "/api/v4/channels/members/me/view":
            guard let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream else {
                XCTFail("Missing view-channel request body"); return
            }
            stream.open()
            defer { stream.close() }
            let body = try? JSONSerialization.jsonObject(with: stream) as? [String: Any]
            guard let channelID = body?["channel_id"] as? String, ["science", "review"].contains(channelID) else {
                XCTFail("Unknown channel in view request"); return
            }
            XCTAssertNil(body?["prev_channel_id"], "Leaving a channel must not include it in the next channel's receipt")
            let latest = Self.states.withLock {
                $0[host, default: .init()].channelReceipts.append(channelID)
                if channelID == "review" {
                    $0[host]?.reviewRead = true
                    return 1
                }
                let latest = $0[host, default: .init()].latest
                $0[host, default: .init()].receipts.append(latest)
                return latest
            }
            json = ["last_viewed_at_times": [channelID: latest * 1000]]
        default: XCTFail("Unexpected request to " + url.path); json = [:]
        }
        let result = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: result, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }
}
