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

    func testNewBuildLinksToSpecificRelease() throws {
        let data = Data(#"{"tag_name":"v0.1.0+10","html_url":"https://example.org"}"#.utf8)
        let release = try UpdateCheck.latest(data: data, status: 200)
        XCTAssertGreaterThan(release.version, try XCTUnwrap(AppVersion(tag: "v0.1.0+9")))
        XCTAssertEqual(release.version.description, "0.1.0 (10)")
        XCTAssertEqual(release.page.absoluteString, "https://github.com/paulgessinger/mflow/releases/tag/v0.1.0+10")
    }

    func testInvalidVersionsAndUnavailableReleasesDoNotReportSuccess() {
        for tag in ["", "v", "v1..0", "v1.0-beta", "v1+", "v1+3+4", "v1+3/path", "v1.0.0.1"] {
            XCTAssertNil(AppVersion(tag: tag), tag)
        }
        for status in [403, 404, 429, 500] {
            XCTAssertThrowsError(try UpdateCheck.latest(data: Data(#"{"tag_name":"v1+1"}"#.utf8), status: status))
        }
        XCTAssertThrowsError(try UpdateCheck.latest(data: Data("{}".utf8), status: 200))
    }
}
