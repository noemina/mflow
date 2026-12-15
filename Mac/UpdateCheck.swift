import AppKit
import Observation

struct AppVersion: Comparable, CustomStringConvertible {
    let marketing: String
    let build: Int?
    private let components: [Int]

    init?(marketing: String, build: String?) {
        func number(_ text: Substring) -> Int? {
            guard text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(text)
        }
        let parts = marketing.split(separator: ".", omittingEmptySubsequences: false)
        let values = parts.compactMap(number)
        guard (1...3).contains(parts.count), values.count == parts.count else { return nil }
        self.marketing = marketing
        components = values + Array(repeating: 0, count: 3 - values.count)
        self.build = build.flatMap { number($0[...]) }
        if build != nil && self.build == nil { return nil }
    }

    init?(tag: String) {
        guard tag.hasPrefix("v") else { return nil }
        let parts = tag.dropFirst().split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        guard let version = parts.first else { return nil }
        self.init(marketing: String(version), build: parts.count == 2 ? String(parts[1]) : nil)
    }

    var description: String { build.map { "\(marketing) (\($0))" } ?? marketing }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.components == rhs.components && lhs.build == rhs.build
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.components != rhs.components { return lhs.components.lexicographicallyPrecedes(rhs.components) }
        return (lhs.build ?? -1) < (rhs.build ?? -1)
    }
}

@MainActor @Observable
final class UpdateCheck {
    typealias Result = (version: AppVersion, page: URL)
    static let shared = UpdateCheck()
    private static let preference = "checkForUpdatesAutomatically"
    private let defaults: UserDefaults
    private let fetch: () async throws -> Result
    private let interval: Duration
    @ObservationIgnored private var schedule: Task<Void, Never>?
    private(set) var available: Result?
    private(set) var checking = false
    var automatic: Bool {
        didSet {
            defaults.set(automatic, forKey: Self.preference)
            if automatic {
                start()
            } else {
                schedule?.cancel()
                schedule = nil
            }
        }
    }

    init(defaults: UserDefaults = .standard, interval: Duration = .seconds(86_400),
         fetch: @escaping () async throws -> Result = UpdateCheck.fetchLatest) {
        self.defaults = defaults
        self.interval = interval
        self.fetch = fetch
        automatic = defaults.object(forKey: Self.preference) as? Bool ?? true
    }

    func start() {
        guard automatic, schedule == nil else { return }
        schedule = Task(priority: .background) { [weak self, interval] in
            while !Task.isCancelled, self != nil {
                await self?.check()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    private struct Release: Decodable {
        let tag_name: String
    }

    enum Failure: Error {
        case unavailable, rateLimited, invalidResponse
    }

    nonisolated static func latest(data: Data, status: Int) throws -> Result {
        switch status {
        case 404: throw Failure.unavailable
        case 403, 429: throw Failure.rateLimited
        case 200: break
        default: throw Failure.invalidResponse
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data),
              let version = AppVersion(tag: release.tag_name),
              let page = URL(string: "https://github.com/paulgessinger/mflow/releases/tag/\(release.tag_name)") else {
            throw Failure.invalidResponse
        }
        return (version, page)
    }

    private static func fetchLatest() async throws -> Result {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let url = URL(string: "https://api.github.com/repos/paulgessinger/mflow/releases/latest")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        return try latest(data: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func check(manual: Bool = false) async {
        guard !checking, !Task.isCancelled else { return }
        checking = true
        defer { checking = false }
        guard let marketing = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let installed = AppVersion(marketing: marketing, build: build) else {
            if manual { show("Couldn’t Check for Updates", "MFlow couldn’t read the installed version.") }
            return
        }
        do {
            let release = try await fetch()
            guard !Task.isCancelled else { return }
            available = release.version > installed ? release : nil
            guard manual else { return }
            if let available {
                show("MFlow \(available.version) Is Available",
                     "You’re using MFlow \(installed). View the release notes and download the update on GitHub.",
                     page: available.page)
            } else {
                show("MFlow Is Up to Date", "You’re using MFlow \(installed). No newer release is available.")
            }
        } catch {
            guard manual else { return }
            switch error {
            case Failure.unavailable:
                show("No Public Release Found", "GitHub couldn’t find a public release of MFlow. Try again later.")
            case Failure.rateLimited:
                show("Couldn’t Check for Updates", "GitHub is limiting requests. Try again later.")
            default:
                show("Couldn’t Check for Updates", "MFlow couldn’t retrieve release information from GitHub. Check your connection and try again.")
            }
        }
    }

    private func show(_ title: String, _ detail: String, page: URL? = nil) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = detail
        if let page {
            alert.addButton(withTitle: "View Release on GitHub")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(page) }
        } else {
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }
}
