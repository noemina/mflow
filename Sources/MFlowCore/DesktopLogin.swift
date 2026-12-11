import Foundation

/// One attempt at Mattermost's desktop SSO handoff.
public actor DesktopLogin {
    public static let server = URL(string: "https://mattermost.web.cern.ch")!
    public static let callbackScheme = "mattermost"

    public nonisolated let browserURL: URL
    private let nonce: String
    private var awaitingCallback = true
    private let send: @Sendable (URLRequest) async throws -> URLResponse

    public init() {
        self.init { request in try await Self.sendExchange(request) }
    }

    init(send: @escaping @Sendable (URLRequest) async throws -> URLResponse) {
        let nonce = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        self.nonce = nonce
        self.send = send
        self.browserURL = Self.server.appendingPathComponent("oauth/gitlab/login")
            .appending(queryItems: [URLQueryItem(name: "desktop_token", value: nonce)])
    }

    public func exchange(callback: URL) async throws -> String {
        guard awaitingCallback else { throw LoginError.invalidCallback }
        awaitingCallback = false
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == Self.callbackScheme,
              parts.host?.lowercased() == Self.server.host,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              parts.percentEncodedPath == "/login/desktop" else {
            throw LoginError.invalidCallback
        }

        let items = parts.queryItems ?? []
        let clientTokens = items.filter { $0.name == "client_token" }
        let serverTokens = items.filter { $0.name == "server_token" }
        guard clientTokens.count == 1, clientTokens[0].value == nonce,
              serverTokens.count == 1, let serverToken = serverTokens[0].value,
              !serverToken.isEmpty else {
            throw LoginError.invalidCallback
        }

        let endpoint = Self.server.appendingPathComponent("api/v4/users/login/desktop_token")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["token": serverToken])
        let response = try await send(request)
        guard let http = response as? HTTPURLResponse, http.url == endpoint else {
            throw MattermostError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else { throw LoginError.exchangeFailed(http.statusCode) }
        guard let token = http.value(forHTTPHeaderField: "Token"), !token.isEmpty,
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw MattermostError.invalidToken }
        return token
    }

    private static func sendExchange(_ request: URLRequest) async throws -> URLResponse {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: ExchangeRedirectPolicy(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request).1
    }

    private final class ExchangeRedirectPolicy: NSObject, URLSessionTaskDelegate {
        // The exchange endpoint returns a session directly. Never forward its single-use token.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private enum LoginError: LocalizedError {
        case invalidCallback
        case exchangeFailed(Int)

        var errorDescription: String? {
            switch self {
            case .invalidCallback:
                return "The browser response did not match this sign-in. Start a new sign-in."
            case .exchangeFailed(let status):
                return "Mattermost could not complete sign-in (HTTP \(status)). Start a new sign-in."
            }
        }
    }
}
