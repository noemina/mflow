import AuthenticationServices
import XCTest
@testable import MFlow

final class BrowserSignInTests: XCTestCase {
    func testBackgroundCallbackReturnsURLOnMainActor() async throws {
        let url = URL(string: "mattermost://example.invalid/login/desktop")!
        let result = await deliverFromBrowser(url: url)
        XCTAssertEqual(try result.get(), url)
    }

    func testBackgroundCancellationReturnsCancellationError() async {
        let error = ASWebAuthenticationSessionError(.canceledLogin)
        let result = await deliverFromBrowser(error: error)
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    func testBackgroundFailureKeepsBrowserError() async {
        let error = ASWebAuthenticationSessionError(.presentationContextInvalid)
        let result = await deliverFromBrowser(error: error)
        XCTAssertThrowsError(try result.get()) {
            XCTAssertEqual(($0 as? ASWebAuthenticationSessionError)?.code, .presentationContextInvalid)
        }
    }

    private func deliverFromBrowser(url: URL? = nil, error: Error? = nil) async -> Result<URL, Error> {
        await withCheckedContinuation { continuation in
            let callback = BrowserSignIn.browserCompletion { result in
                MainActor.preconditionIsolated()
                continuation.resume(returning: result)
            }
            DispatchQueue.global().async {
                dispatchPrecondition(condition: .notOnQueue(.main))
                callback(url, error)
            }
        }
    }
}
