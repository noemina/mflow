import AppKit
import AuthenticationServices
import MFlowCore

@MainActor
final class BrowserSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var attemptID: UUID?
    private var task: Task<String, Error>?
    private var browser: ASWebAuthenticationSession?
    private var callback: CheckedContinuation<URL, Error>?
    private var window: NSWindow?

    func signIn(server: URL, provider: DesktopLogin.Provider) async throws -> String {
        try Task.checkCancellation()
        guard task == nil else { throw BrowserError.alreadySigningIn }
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { throw BrowserError.noWindow }
        self.window = window

        let id = UUID()
        attemptID = id
        let work = Task {
            try Task.checkCancellation()
            let login = DesktopLogin(server: server, provider: provider)
            let url = try await awaitCallback(for: login.browserURL, attempt: id)
            try Task.checkCancellation()
            let token = try await login.exchange(callback: url)
            try Task.checkCancellation()
            return token
        }
        task = work
        defer {
            if attemptID == id {
                task = nil
                attemptID = nil
                self.window = nil
            }
        }

        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
            Task { @MainActor in
                if self.attemptID == id { self.cancel() }
            }
        }
    }

    func cancel() {
        attemptID = nil
        task?.cancel()
        task = nil
        browser?.cancel()
        finishPrompt(.failure(CancellationError()))
        window = nil
    }

    private func awaitCallback(for url: URL, attempt id: UUID) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            guard attemptID == id, !Task.isCancelled else {
                continuation.resume(throwing: CancellationError())
                return
            }
            callback = continuation
            let completion = Self.browserCompletion { result in
                guard self.attemptID == id else { return }
                self.finishPrompt(result)
            }
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: DesktopLogin.callbackScheme,
                                                     completionHandler: completion)
            session.presentationContextProvider = self
            browser = session
            if !session.start() { finishPrompt(.failure(BrowserError.couldNotSignIn)) }
        }
    }

    // AuthenticationServices can call this block on Safari's XPC queue.
    nonisolated static func browserCompletion(
        _ finish: @escaping @MainActor @Sendable (Result<URL, Error>) -> Void
    ) -> @Sendable (URL?, Error?) -> Void {
        { url, error in
            Task { @MainActor in
                if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    finish(.failure(CancellationError()))
                } else if let error {
                    finish(.failure(error))
                } else if let url {
                    finish(.success(url))
                } else {
                    finish(.failure(BrowserError.couldNotSignIn))
                }
            }
        }
    }

    private func finishPrompt(_ result: Result<URL, Error>) {
        browser = nil
        callback?.resume(with: result)
        callback = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        window ?? ASPresentationAnchor()
    }

    private enum BrowserError: LocalizedError {
        case alreadySigningIn, noWindow, couldNotSignIn

        var errorDescription: String? {
            switch self {
            case .alreadySigningIn: return "A sign-in is already in progress."
            case .noWindow: return "Open the MFlow window to start sign-in."
            case .couldNotSignIn: return "The browser could not complete sign-in. Try again."
            }
        }
    }
}
