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

extension UpdateCheckTests {
    @MainActor
    func testBackgroundChecksKeepLastResultOnTransientFailureAndClearWhenCurrent() async throws {
        let page = try XCTUnwrap(URL(string: "https://github.com/paulgessinger/mflow/releases"))
        let newer = try XCTUnwrap(AppVersion(tag: "v99999.0+1"))
        let old = try XCTUnwrap(AppVersion(tag: "v0+0"))
        var calls = 0
        let updates = UpdateCheck {
            calls += 1
            if calls == 2 { throw URLError(.notConnectedToInternet) }
            return (calls == 1 ? newer : old, page)
        }
        await updates.check()
        XCTAssertEqual(updates.available?.version, newer)
        await updates.check()
        XCTAssertEqual(updates.available?.page, page)
        await updates.check()
        XCTAssertNil(updates.available)
        XCTAssertFalse(updates.checking)
    }

    @MainActor
    func testPeriodicChecksCanBeDisabledAcrossLaunches() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var calls = 0
        let updates = UpdateCheck(defaults: defaults, interval: .milliseconds(10)) {
            calls += 1
            throw UpdateCheck.Failure.unavailable
        }
        XCTAssertTrue(updates.automatic)
        updates.start()
        updates.start()
        let deadline = ContinuousClock.now + .seconds(2)
        while calls < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        updates.automatic = false
        let stopped = calls
        XCTAssertGreaterThanOrEqual(stopped, 2)
        let relaunched = UpdateCheck(defaults: defaults) {
            calls += 1
            throw UpdateCheck.Failure.unavailable
        }
        XCTAssertFalse(relaunched.automatic)
        relaunched.start()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(calls, stopped)
    }
}
