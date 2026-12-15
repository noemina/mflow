import Foundation
import XCTest
@testable import MFlowCore

extension MattermostClientTests {
    func testPermalinksUseOwningTeamSlugForChannelsAndRedirectForDMs() async throws {
        let channels = try await client().channels(for: "sam")
        let server = URL(string: "https://chat.example.org")!
        for channel in channels {
            let path = channel.id == "open" ? "/ops/pl/reply" : "/_redirect/pl/reply"
            XCTAssertEqual(channel.permalink(to: "reply", on: server).absoluteString, server.absoluteString + path)
        }
        let restored = try JSONDecoder().decode([MMChannel].self, from: JSONEncoder().encode(channels))
        XCTAssertEqual(restored, channels)
    }

    func testPermalinkWithoutTeamDirectoryUsesRedirect() async throws {
        let channels = try await client(token: "limited").channels(for: "sam")
        let channel = try XCTUnwrap(channels.first { $0.id == "open" })
        XCTAssertEqual(channel.permalink(to: "post", on: URL(string: "https://chat.example.org")!).path, "/_redirect/pl/post")
    }
}
