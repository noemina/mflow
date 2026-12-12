import AppIntents
import AppKit
import Foundation

enum MFlowFocusMode: String, AppEnum {
    case all, direct, privateText
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Inbox notifications"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .all: "Everything in Inbox", .direct: "Direct messages only", .privateText: "Hide message text"
    ]
}

struct MFlowFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Filter MFlow Inbox notifications"
    @Parameter(title: "Notifications", default: .all) var mode: MFlowFocusMode
    var displayRepresentation: DisplayRepresentation { MFlowFocusMode.caseDisplayRepresentations[mode] ?? "Inbox" }
    var appContext: FocusFilterAppContext {
        FocusFilterAppContext(targetContentIdentifierPrefix: mode == .direct ? "direct." : nil)
    }
    func perform() async throws -> some IntentResult { .result() }
    static func activeMode(fallback: InboxFocusMode) async -> InboxFocusMode {
        guard let current = try? await current else { return fallback }
        switch current.mode {
        case .all: return .all
        case .direct: return .directOnly
        case .privateText: return .hideText
        }
    }
}

struct InboxCountIntent: AppIntent {
    static let title: LocalizedStringResource = "Get MFlow Inbox Count"
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        if let store = WorkspaceIntegration.shared.store, store.user != nil { return .result(value: store.inbox.conversationCount) }
        return .result(value: try TransferMailbox.directory().unread)
    }
}

struct SendToMFlowIntent: AppIntent {
    static let title: LocalizedStringResource = "Send to Mattermost"
    @Parameter(title: "Conversation name or ID") var channel: String
    @Parameter(title: "Message") var message: String?
    @Parameter(title: "Files", inputConnectionBehavior: .connectToPreviousIntentResult) var files: [IntentFile]?
    @Parameter(title: "Thread root ID or last") var thread: String?

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let directory = try TransferMailbox.directory()
        let matches = directory.destinations.filter { $0.matches(channel) }
        guard matches.count == 1, let destination = matches.first else { throw TransferFailure("Choose a unique conversation name or its ID.") }
        let rootID = thread == "last" ? destination.latestThread : thread
        if thread == "last" && rootID == nil { throw TransferFailure("This conversation has no recent thread.") }
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var urls: [URL] = []
        for (index, file) in (files ?? []).enumerated() {
            let sub = folder.appending(path: String(index))
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let url = sub.appending(component: URL(filePath: file.filename).lastPathComponent)
            try file.data.write(to: url); urls.append(url)
        }
        let id = try TransferMailbox.submit(files: urls, directory: directory, channel: destination, thread: rootID, message: message ?? "")
        if let store = WorkspaceIntegration.shared.store, store.user != nil {
            await WorkspaceIntegration.shared.deliver(id)
        } else {
            _ = NSWorkspace.shared.open(URL(string: "mflow://deliver/" + id.uuidString)!)
        }
        let receiptURL = try TransferMailbox.jobFolder(id).appending(path: "result.json")
        for _ in 0..<240 {
            if let bytes = try? Data(contentsOf: receiptURL), let receipt = try? JSONDecoder().decode(TransferReceipt.self, from: bytes) {
                if !receipt.success { throw TransferFailure(receipt.message) }
                return .result(value: receipt.message)
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw TransferFailure("Delivery has not been confirmed. Check MFlow before retrying.")
    }
}

struct MFlowShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: InboxCountIntent(), phrases: ["Get my Inbox count in \(.applicationName)"],
                    shortTitle: "Inbox Count", systemImageName: "tray")
        AppShortcut(intent: SendToMFlowIntent(), phrases: ["Send a message with \(.applicationName)"],
                    shortTitle: "Send to Mattermost", systemImageName: "paperplane")
    }
}
