import AppKit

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

enum UpdateCheck {
    private struct Release: Decodable {
        let tag_name: String
    }

    enum Failure: Error {
        case unavailable, rateLimited, invalidResponse
    }

    static func latest(data: Data, status: Int) throws -> (version: AppVersion, page: URL) {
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

    @MainActor static func check() async {
        guard let marketing = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let installed = AppVersion(marketing: marketing, build: build) else {
            show("Couldn’t Check for Updates", "MFlow couldn’t read the installed version.")
            return
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let url = URL(string: "https://api.github.com/repos/paulgessinger/mflow/releases/latest")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            let release = try latest(data: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
            if release.version > installed {
                show("MFlow \(release.version) Is Available",
                     "You’re using MFlow \(installed). View the release notes and download the update on GitHub.",
                     page: release.page)
            } else {
                show("MFlow Is Up to Date", "You’re using MFlow \(installed). No newer release is available.")
            }
        } catch Failure.unavailable {
            show("No Public Release Found", "GitHub couldn’t find a public release of MFlow. Try again later.")
        } catch Failure.rateLimited {
            show("Couldn’t Check for Updates", "GitHub is limiting requests. Try again later.")
        } catch {
            show("Couldn’t Check for Updates", "MFlow couldn’t retrieve release information from GitHub. Check your connection and try again.")
        }
    }

    @MainActor private static func show(_ title: String, _ detail: String, page: URL? = nil) {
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
