import Foundation
import XCTest
@testable import MFlowCore

final class DesktopLoginTests: XCTestCase {
    private func nonce(_ login: DesktopLogin) throws -> String {
        let components = try XCTUnwrap(URLComponents(url: login.browserURL, resolvingAgainstBaseURL: false))
        return try XCTUnwrap(components.queryItems?.first { $0.name == "desktop_token" }?.value)
    }

    private func callback(_ login: DesktopLogin) throws -> URL {
        try XCTUnwrap(URL(string: "mattermost://mattermost.web.cern.ch/login/desktop?client_token=\(nonce(login))&server_token=one-use"))
    }

    func testCERNLoginStartsWithFreshDesktopNonce() throws {
        let first = DesktopLogin()
        XCTAssertEqual(first.browserURL.scheme, "https")
        XCTAssertEqual(first.browserURL.host, "mattermost.web.cern.ch")
        XCTAssertEqual(first.browserURL.path, "/oauth/gitlab/login")
        let token = try nonce(first)
        XCTAssertEqual(token.count, 64)
        XCTAssertTrue(token.allSatisfy(\.isHexDigit))
        XCTAssertNotEqual(token, try nonce(DesktopLogin()))
    }

    func testExchangeConsumesCallbackAndReturnsMattermostSession() async throws {
        let login = DesktopLogin { request in
            XCTAssertEqual(request.url?.absoluteString, "https://mattermost.web.cern.ch/api/v4/users/login/desktop_token")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let body = try XCTUnwrap(request.httpBody)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), ["token": "one-use"])
            return HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                                   headerFields: ["token": "session-value"])!
        }
        let callback = try callback(login)
        let session = try await login.exchange(callback: callback)
        XCTAssertEqual(session, "session-value")
        do {
            _ = try await login.exchange(callback: callback)
            XCTFail("The same callback was exchanged twice")
        } catch {}
    }

    func testUnrelatedOrAmbiguousCallbacksAreRejectedBeforeExchange() async throws {
        let mutations: [(inout URLComponents) -> Void] = [
            { $0.scheme = "https" },
            { $0.host = "example.org" },
            { $0.user = "someone" },
            { $0.port = 9443 },
            { $0.path = "/login" },
            { $0.fragment = "fragment" },
            { $0.queryItems?[0].value = "other-attempt" },
            { $0.queryItems?.append(URLQueryItem(name: "client_token", value: "duplicate")) },
            { $0.queryItems?.append(URLQueryItem(name: "server_token", value: "duplicate")) },
            { $0.queryItems?.removeLast() },
            { $0.queryItems?[1].value = "" },
        ]
        for (index, mutate) in mutations.enumerated() {
            let login = DesktopLogin { _ in
                XCTFail("Unexpected HTTP call for callback variation \(index)")
                throw URLError(.badURL)
            }
            var parts = try XCTUnwrap(URLComponents(url: callback(login), resolvingAgainstBaseURL: false))
            mutate(&parts)
            let url = try XCTUnwrap(parts.url)
            do {
                _ = try await login.exchange(callback: url)
                XCTFail("Accepted callback variation \(index)")
            } catch {}
        }
    }

    func testRejectsUnsuccessfulExchangeMissingHeaderOrUnexpectedOrigin() async throws {
        let endpoint = DesktopLogin.server.appendingPathComponent("api/v4/users/login/desktop_token")
        for (url, status, headers): (URL, Int, [String: String]) in [
            (endpoint, 403, ["Token": "discard"]),
            (endpoint, 307, ["Location": "https://example.org"]),
            (endpoint, 200, [:]),
            (URL(string: "https://example.org")!, 200, ["Token": "discard"]),
        ] {
            let login = DesktopLogin { _ in
                HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
            }
            do {
                _ = try await login.exchange(callback: callback(login))
                XCTFail("Unexpected session for HTTP \(status) at \(url)")
            } catch {}
        }
    }
}
