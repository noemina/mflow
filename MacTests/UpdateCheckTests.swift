import XCTest
@testable import MFlow

final class UpdateCheckTests: XCTestCase {
    func testMarketingVersionTakesPriorityOverBuild() throws {
        let installed = try XCTUnwrap(AppVersion(marketing: "0.9.0", build: "12"))
        XCTAssertGreaterThan(try XCTUnwrap(AppVersion(tag: "v0.10.0+4")), installed)
        XCTAssertLessThan(try XCTUnwrap(AppVersion(tag: "v0.8.9+99")), installed)
        XCTAssertEqual(try XCTUnwrap(AppVersion(tag: "v0.9+12")), installed)
        XCTAssertLessThan(try XCTUnwrap(AppVersion(tag: "v0.9.0")), installed)
        XCTAssertGreaterThan(try XCTUnwrap(AppVersion(tag: "v1.0.0")), installed)
    }

    func testStableReleaseHistory() throws {
        let data = Data("""
        [
          {"tag_name":"v1+9","draft":false,"prerelease":false},
          {"tag_name":"v1+10","draft":false,"prerelease":false,"body":"- New","html_url":"https://example.org"},
          {"tag_name":"v1+11","draft":false,"prerelease":true},
          {"tag_name":"v1+12","draft":true,"prerelease":false},
          {"tag_name":"v1+3/path","draft":false,"prerelease":false}
        ]
        """.utf8)
        let entries = try PublishedRelease.decode(data)
        XCTAssertEqual(entries.map(\.notes), ["- New", ""])
        XCTAssertEqual(entries.first?.page.absoluteString, "https://github.com/paulgessinger/mflow/releases/tag/v1+10")
        XCTAssertThrowsError(try PublishedRelease.decode(Data("{}".utf8)))
    }

    func testInvalidVersions() {
        for tag in ["", "v", "v1..0", "v1.0-beta", "v1+", "v1+3+4", "v1+3/path", "v1.0.0.1"] {
            XCTAssertNil(AppVersion(tag: tag), tag)
        }
    }
}
