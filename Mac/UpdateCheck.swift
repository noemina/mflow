import Combine
import Sparkle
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
final class UpdateCheck: NSObject, SPUUpdaterDelegate {
    static let shared = UpdateCheck()
    @ObservationIgnored private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
    @ObservationIgnored private var observations = Set<AnyCancellable>()
    private(set) var available: String?
    private(set) var canCheck = false
    private var checksEnabled = true
    private var downloadsEnabled = false

    var automatic: Bool {
        get { checksEnabled }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var installAutomatically: Bool {
        get { downloadsEnabled }
        set { controller.updater.automaticallyDownloadsUpdates = newValue }
    }

    func start() {
        guard observations.isEmpty else { return }
        let updater = controller.updater
        let defaults = UserDefaults.standard
        let legacy = "checkForUpdatesAutomatically"
        if let previous = defaults.object(forKey: legacy) as? Bool {
            updater.automaticallyChecksForUpdates = previous
            defaults.removeObject(forKey: legacy)
        }
        updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] in self?.canCheck = $0 }.store(in: &observations)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] in self?.checksEnabled = $0 }.store(in: &observations)
        updater.publisher(for: \.automaticallyDownloadsUpdates)
            .sink { [weak self] in self?.downloadsEnabled = $0 }.store(in: &observations)
        controller.startUpdater()
    }

    func check() { controller.checkForUpdates(nil) }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        available = "\(item.displayVersionString) (\(item.versionString))"
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) { available = nil }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip { available = nil }
    }
}
