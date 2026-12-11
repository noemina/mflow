import AppKit
import CoreSpotlight
import MFlowCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct AttachmentRecord: Codable, Hashable, Identifiable, Sendable {
    let file: MMFile
    let postID: String
    let channelID: String
    let userID: String
    let createdAt: Date
    let message: String
    var id: String { file.id }
}

struct StagedAttachment: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let url: URL
    let name: String
    let size: Int64
    let pageCount: Int?
}

/// Selection and preview navigation belong to the originating window, including detached threads.
@MainActor @Observable
final class AttachmentWindowState {
    weak var window: NSWindow?
    var selectedID: String?
    var hoveredID: String?
    var selectedFiles: [MMFile] = []
    var hoveredFiles: [MMFile] = []
    private(set) var spaceOwner: UUID?
    var previewRequest: AttachmentStore.PreviewRequest?

    func select(_ file: MMFile, among files: [MMFile], owner: UUID? = nil) {
        spaceOwner = owner; selectedID = file.id; selectedFiles = files
    }
    func claimSpace(for owner: UUID) {
        if spaceOwner != owner { resetFocus(); spaceOwner = owner }
    }
    func releaseSpace(for owner: UUID) {
        if spaceOwner == owner { resetFocus(); spaceOwner = nil }
    }
    func hover(_ file: MMFile, among files: [MMFile], inside: Bool) {
        if inside { hoveredID = file.id; hoveredFiles = files }
        else if hoveredID == file.id { hoveredID = nil; hoveredFiles = [] }
    }
    func resetFocus() {
        selectedID = nil; hoveredID = nil; selectedFiles = []; hoveredFiles = []
        previewRequest = nil
    }

}

@MainActor @Observable
final class AttachmentStore {
    static let automaticDownloadLimit: Int64 = 20 * 1024 * 1024
    private(set) var records: [String: AttachmentRecord] = [:]
    private(set) var details: [String: AttachmentInfo] = [:]
    private(set) var localFiles: [String: URL] = [:]
    private(set) var failures: [String: String] = [:]
    private(set) var downloading: Set<String> = []
    var message: String?
    @ObservationIgnored private let windows = NSMapTable<NSWindow, AttachmentWindowState>.weakToWeakObjects()
    private var staging: [String: [StagedAttachment]] = [:]
    private var uploaded: [String: String] = [:]
    @ObservationIgnored private var jobs: [String: Task<URL, Error>] = [:]
    @ObservationIgnored private var pendingIndex: Task<Void, Never>?
    @ObservationIgnored private var metadataJobs: Set<String> = []
    @ObservationIgnored private var removedPosts: Set<String> = []
    @ObservationIgnored private var revokedFiles: Set<String> = []
    @ObservationIgnored private var permittedChannels: Set<String>?
    @ObservationIgnored private var pinned: [NSPanel] = []
    @ObservationIgnored private var client: MattermostClient?
    @ObservationIgnored private var accountID: String?
    @ObservationIgnored private var generation = UUID()
    private let cacheRoot: URL
    private let supportRoot: URL

    struct PreviewRequest {
        let id = UUID()
        let file: MMFile
        let files: [MMFile]
        weak var window: NSWindow?
    }

    init(cacheRoot: URL? = nil, supportRoot: URL? = nil) {
        self.cacheRoot = cacheRoot ?? URL.cachesDirectory.appending(path: "MFlowAttachments")
        self.supportRoot = supportRoot ?? URL.applicationSupportDirectory.appending(path: "MFlowAttachments")
    }

    private struct Index: Codable {
        var records: [String: AttachmentRecord]
        var details: [String: AttachmentInfo]
        var drafts: [String: [StagedAttachment]]
        var uploaded: [String: String]
    }

    func configure(client: MattermostClient?, accountID: String?) {
        self.client = client
        guard self.accountID != accountID else { return }
        if let current = self.accountID, let index = indexURL { saveIndex(to: index, for: current) }
        for job in jobs.values { job.cancel() }
        pendingIndex?.cancel()
        jobs = [:]; downloading = []; metadataJobs = []
        removedPosts = []; revokedFiles = []; permittedChannels = nil
        generation = UUID()
        self.accountID = accountID
        records = [:]; details = [:]; localFiles = [:]; failures = [:]; staging = [:]; uploaded = [:]
        windowStates.forEach { $0.resetFocus() }; message = nil
        for panel in pinned { panel.close() }
        pinned = []
        guard let url = indexURL, let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(Index.self, from: data) else { return }
        records = index.records
        details = index.details
        staging = index.drafts.mapValues { $0.filter { validStagedURL($0) && FileManager.default.fileExists(atPath: $0.url.path) } }
        uploaded = index.uploaded
        for record in records.values {
            if let path = try? cachedURL(record.file), FileManager.default.fileExists(atPath: path.path) { localFiles[record.id] = path }
        }
    }

    func purgeCurrentAccount() {
        guard let accountID, Self.safeID(accountID), let support else { return }
        let files = cacheRoot.appending(component: accountID, directoryHint: .isDirectory)
        configure(client: nil, accountID: nil)
        for directory in [files, support] where FileManager.default.fileExists(atPath: directory.path) {
            do { try FileManager.default.removeItem(at: directory) }
            catch { message = "Could not clear local attachments. \(error.localizedDescription)" }
        }
    }

    func prune(keepingChannels ids: Set<String>) {
        permittedChannels = ids
        removeRecords(records.values.filter { !$0.channelID.isEmpty && !ids.contains($0.channelID) })
    }

    func removeAttachments(forPostID id: String) {
        removedPosts.insert(id)
        removeRecords(records.values.filter { $0.postID == id })
    }

    private func canRead(post: String, channel: String) -> Bool {
        !removedPosts.contains(post) && (channel.isEmpty || permittedChannels?.contains(channel) != false)
    }

    private func removeRecords(_ removed: [AttachmentRecord]) {
        guard !removed.isEmpty else { return }
        let ids = Set(removed.map(\.id))
        revokedFiles.formUnion(ids)
        for item in removed {
            jobs[item.id]?.cancel()
            metadataJobs.remove(item.id)
            if let url = try? cachedURL(item.file) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            records[item.id] = nil; details[item.id] = nil; localFiles[item.id] = nil; failures[item.id] = nil
        }
        let spotlightIDs = removed.map { "mflow://file/" + $0.channelID + "/" + $0.postID + "/" + $0.id }
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: spotlightIDs, completionHandler: nil)
        for state in windowStates {
            if state.selectedFiles.contains(where: { ids.contains($0.id) }) ||
                state.hoveredFiles.contains(where: { ids.contains($0.id) }) ||
                state.previewRequest?.files.contains(where: { ids.contains($0.id) }) == true { state.resetFocus() }
        }
        for panel in pinned where panel.identifier.map({ ids.contains($0.rawValue) }) == true { panel.close() }
        pinned.removeAll { !$0.isVisible }
        if let accountID, let indexURL { saveIndex(to: indexURL, for: accountID) }
    }

    private static func safeID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    private var support: URL? {
        guard let accountID, Self.safeID(accountID) else { return nil }
        return supportRoot.appending(component: accountID, directoryHint: .isDirectory)
    }
    private var indexURL: URL? { support?.appending(path: "index.json") }

    private func saveIndex(to url: URL, for account: String) {
        guard account == accountID else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Index(records: records, details: details, drafts: staging, uploaded: uploaded))
                .write(to: url, options: .atomic)
        } catch { message = "Could not save the file index. \(error.localizedDescription)" }
    }

    private func changed() {
        pendingIndex?.cancel()
        guard let accountID, let url = indexURL else { return }
        pendingIndex = Task {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            saveIndex(to: url, for: accountID)
        }
    }

    func ingest(_ posts: [MMPost]) {
        var dirty = false
        for post in posts where canRead(post: post.id, channel: post.channelID) {
            for file in post.files {
                revokedFiles.remove(file.id)
                let record = AttachmentRecord(file: file, postID: post.id, channelID: post.channelID,
                                              userID: post.userID, createdAt: post.createdAt, message: post.message)
                if records[file.id] != record { records[file.id] = record; dirty = true }
            }
        }
        if dirty { changed() }
    }

    func resolveMetadata(for post: MMPost) async {
        ingest([post])
        guard let client, canRead(post: post.id, channel: post.channelID) else { return }
        let current = generation
        for id in post.fileIDs where records[id] == nil && !metadataJobs.contains(id) {
            metadataJobs.insert(id)
            do {
                let file = try await client.fileInfo(id)
                guard current == generation, canRead(post: post.id, channel: post.channelID) else { return }
                revokedFiles.remove(id)
                records[id] = AttachmentRecord(file: file, postID: post.id, channelID: post.channelID,
                                               userID: post.userID, createdAt: post.createdAt, message: post.message)
                changed()
            } catch { if current == generation { failures[id] = error.localizedDescription } }
            if current == generation { metadataJobs.remove(id) }
        }
    }

    func files(for post: MMPost) -> [MMFile] {
        let known = Dictionary(post.files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        return (post.fileIDs + post.files.map(\.id)).compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return known[id] ?? records[id]?.file
        }
    }

    func search(_ terms: String, page: Int = 0) async throws -> [AttachmentRecord] {
        guard let client else { return [] }
        let current = generation
        let files = try await client.searchFiles(terms, page: page)
        guard current == generation, !Task.isCancelled else { throw CancellationError() }
        let found = files.filter { canRead(post: $0.postID ?? "", channel: $0.channelID ?? "") }.map { file in
            records[file.id] ?? AttachmentRecord(file: file, postID: file.postID ?? "", channelID: file.channelID ?? "",
                                                  userID: file.userID ?? "", createdAt: file.createdAt ?? .distantPast, message: "")
        }
        for entry in found { revokedFiles.remove(entry.id); records[entry.id] = entry }
        if !found.isEmpty { changed() }
        return found
    }

    func info(for file: MMFile) -> AttachmentInfo? { details[file.id] }

    private func cachedURL(_ file: MMFile) throws -> URL {
        guard let accountID, Self.safeID(accountID), Self.safeID(file.id) else { throw MattermostError.invalidIdentifier }
        let name = (file.name as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return cacheRoot.appending(component: accountID).appending(component: file.id).appending(component: name)
    }

    func url(for file: MMFile) async throws -> URL {
        guard !revokedFiles.contains(file.id) else { throw CocoaError(.fileReadNoPermission) }
        let path = try cachedURL(file)
        if let job = jobs[file.id] { return try await job.value }
        if details[file.id] != nil, let local = localFiles[file.id], FileManager.default.fileExists(atPath: local.path) { return local }
        let current = generation
        let job = Task<URL, Error> {
            let fm = FileManager.default
            if !fm.fileExists(atPath: path.path) {
                guard let client else { throw URLError(.notConnectedToInternet) }
                try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                try await client.downloadFile(file.id, to: path)
            }
            try Task.checkCancellation()
            guard current == generation else { throw CancellationError() }
            localFiles[file.id] = path
            if details[file.id] == nil || (file.isPDF && details[file.id]?.pageCount == nil) {
                await inspect(path, file: file, generation: current)
            }
            return path
        }
        jobs[file.id] = job; downloading.insert(file.id); failures[file.id] = nil
        defer { if current == generation { jobs[file.id] = nil; downloading.remove(file.id) } }
        do { return try await job.value } catch {
            if current == generation { failures[file.id] = job.isCancelled ? "Download cancelled" : error.localizedDescription }
            throw error
        }
    }

    private func inspect(_ url: URL, file: MMFile, generation current: UUID) async {
        let info = await AttachmentRenderer.shared.inspect(url, pdf: file.isPDF)
        guard current == generation, !revokedFiles.contains(file.id) else { return }
        details[file.id] = info
        changed()
        if file.isPDF && info.pageCount != nil {
            Task {
                let pages = await AttachmentRenderer.extractText(url)
                guard current == generation, !revokedFiles.contains(file.id) else { return }
                details[file.id]?.textPages = pages
                if let accountID, let record = records[file.id] {
                    WorkspaceIntegration.shared.indexAttachment(id: file.id, name: file.name, text: pages.joined(separator: "\n"),
                                                                 channel: record.channelID, post: record.postID, account: accountID)
                }
                changed()
            }
        }
    }

    func importLocal(_ localURL: URL, as file: MMFile) async throws {
        let current = generation
        let dest = try cachedURL(file)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.copyItem(at: localURL, to: dest) }
        localFiles[file.id] = dest
        await inspect(dest, file: file, generation: current)
    }

    func prepare(_ file: MMFile) async {
        guard failures[file.id] == nil,
              localFiles[file.id] != nil || ((file.isPDF || file.isImage) && file.size <= Self.automaticDownloadLimit) else { return }
        _ = try? await url(for: file)
    }

    private var windowStates: [AttachmentWindowState] {
        windows.objectEnumerator()?.allObjects.compactMap { $0 as? AttachmentWindowState } ?? []
    }

    func bind(_ state: AttachmentWindowState, to window: NSWindow?) {
        if let old = state.window, windows.object(forKey: old) === state { windows.removeObject(forKey: old) }
        state.window = window
        if let window { windows.setObject(state, forKey: window) }
    }

    func quickLook(_ file: MMFile, among files: [MMFile], in source: AttachmentWindowState? = nil) {
        let active = (NSApp.keyWindow.flatMap(windows.object(forKey:))) ?? NSApp.mainWindow.flatMap(windows.object(forKey:))
        guard let state = source ?? active, let window = state.window else { return }
        state.select(file, among: files, owner: state.spaceOwner)
        var ids: Set<String> = []
        let items = (files + [file]).filter { ids.insert($0.id).inserted }
        state.previewRequest = PreviewRequest(file: file, files: items, window: window)
    }

    func cancelDownload(_ file: MMFile) { jobs[file.id]?.cancel() }

    func saveAs(_ file: MMFile) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (file.name as NSString).lastPathComponent
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            Task {
                do {
                    try await self.export(file, to: destination)
                } catch { self.message = error.localizedDescription }
            }
        }
    }

    func export(_ file: MMFile, to destination: URL) async throws {
        let origin = try await url(for: file)
        let scope = destination.startAccessingSecurityScopedResource()
        defer { if scope { destination.stopAccessingSecurityScopedResource() } }
        try await Task.detached(priority: .userInitiated) {
            // The replacement directory is on the destination's volume. Interrupted copies leave the existing export intact.
            let fm = FileManager.default
            let working = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                     appropriateFor: destination, create: true)
            defer { try? fm.removeItem(at: working) }
            let copy = working.appending(component: destination.lastPathComponent)
            try fm.copyItem(at: origin, to: copy)
            if fm.fileExists(atPath: destination.path) { _ = try fm.replaceItemAt(destination, withItemAt: copy) }
            else { try fm.moveItem(at: copy, to: destination) }
        }.value
    }

    func open(_ file: MMFile) {
        Task {
            do {
                let fileURL = try await url(for: file)
                if !NSWorkspace.shared.open(fileURL) { throw CocoaError(.fileReadUnknown) }
            } catch { message = "Could not open \(file.name). \(error.localizedDescription)" }
        }
    }

    func notificationImage(for file: MMFile) async -> URL? {
        guard file.isPDF || file.isImage, file.size <= Self.automaticDownloadLimit || localFiles[file.id] != nil else { return nil }
        do {
            let source = try await url(for: file)
            guard info(for: file)?.isPlot == true,
                  let data = await AttachmentRenderer.shared.png(source, pdf: file.isPDF, pixelWidth: 640) else { return nil }
            let output = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString + ".png")
            try data.write(to: output, options: .atomic)
            return output
        } catch { return nil }
    }

    func copyPNG(_ file: MMFile) {
        Task {
            do {
                let fileURL = try await url(for: file)
                guard let data = await AttachmentRenderer.shared.png(fileURL, pdf: file.isPDF) else { throw CocoaError(.fileReadCorruptFile) }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(data, forType: .png)
            } catch { message = error.localizedDescription }
        }
    }

    func pin(_ file: MMFile) {
        let current = generation
        Task { [self] in
            do {
                let fileURL = try await url(for: file)
                guard let cg = await AttachmentRenderer.shared.image(fileURL, pdf: file.isPDF, pixelWidth: 1800),
                      current == generation, !revokedFiles.contains(file.id) else { return }
                let size = NSSize(width: 430, height: min(600, max(130, 430 / Double(cg.width) * Double(cg.height))) + 36)
                let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .utilityWindow],
                                    backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.level = .floating
                panel.identifier = NSUserInterfaceItemIdentifier(file.id)
                panel.title = file.name
                let plot = PinnedPlot(image: cg, name: file.name) { [weak self] in
                    guard let self, self.generation == current else { throw CancellationError() }
                    let route = try await self.originalMessage(for: file)
                    WorkspaceIntegration.shared.reveal(route)
                }
                panel.contentView = NSHostingView(rootView: plot)
                panel.center(); panel.orderFront(nil)
                pinned.removeAll { !$0.isVisible }; pinned.append(panel)
            } catch { if current == generation { message = error.localizedDescription } }
        }
    }

    func originalMessage(for file: MMFile) async throws -> JumpRoute {
        let record = records[file.id]
        let postID = record?.postID ?? file.postID ?? ""
        guard !postID.isEmpty else {
            throw TransferFailure("The original message is unavailable.")
        }
        var channelID = record?.channelID ?? file.channelID ?? ""
        if channelID.isEmpty {
            guard let client else { throw URLError(.notConnectedToInternet) }
            let current = generation
            channelID = try await client.singlePost(postID).channelID
            guard current == generation else { throw CancellationError() }
        }
        guard !channelID.isEmpty, canRead(post: postID, channel: channelID), !revokedFiles.contains(file.id) else {
            throw TransferFailure("The original message is unavailable.")
        }
        return .message(channelID: channelID, postID: postID)
    }

    var stagingKeys: [String] { staging.compactMap { $0.value.isEmpty ? nil : $0.key } }

    func staged(for key: String) -> [StagedAttachment] { staging[key] ?? [] }

    func stage(urls: [URL], for key: String) async throws {
        guard let support else { throw URLError(.userAuthenticationRequired) }
        let current = generation
        for source in urls {
            guard source.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
            let scope = source.startAccessingSecurityScopedResource()
            defer { if scope { source.stopAccessingSecurityScopedResource() } }
            let properties = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard properties.isRegularFile == true, properties.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
            let id = UUID()
            let dir = support.appending(path: "Staging").appending(component: id.uuidString)
            let url = dir.appending(component: source.lastPathComponent)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            do {
                try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: source, to: url) }.value
                let info = await AttachmentRenderer.shared.inspect(url, pdf: url.pathExtension.lowercased() == "pdf")
                guard current == generation else { throw CancellationError() }
                let item = StagedAttachment(id: id, url: url, name: source.lastPathComponent, size: Int64(properties.fileSize ?? 0), pageCount: info.pageCount)
                staging[key, default: []].append(item)
                if let accountID, let indexURL { saveIndex(to: indexURL, for: accountID) }
            } catch { try? FileManager.default.removeItem(at: dir); throw error }
        }
    }

    func stage(_ urls: [URL], for key: String) {
        Task {
            do { try await stage(urls: urls, for: key) } catch { message = error.localizedDescription }
        }
    }

    func pickFiles(for key: String) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.begin { response in
            if response == .OK { self.stage(panel.urls, for: key) }
        }
    }

    @discardableResult func pasteFiles(for key: String) -> Bool {
        let pasteboard = NSPasteboard.general
        if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
            stage(files, for: key); return true
        }
        let payload: (Data, String)?
        if let data = pasteboard.data(forType: .pdf) { payload = (data, "Pasted document.pdf") }
        else if let data = pasteboard.data(forType: .png) { payload = (data, "Pasted image.png") }
        else if let data = pasteboard.data(forType: .tiff) { payload = (data, "Pasted image.tiff") }
        else { payload = nil }
        guard let (data, name) = payload else { return false }
        Task {
            let dir = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let file = dir.appending(component: name)
                try data.write(to: file)
                try await stage(urls: [file], for: key)
            } catch { message = error.localizedDescription }
        }
        return true
    }

    func uploadStaged(_ items: [StagedAttachment], in channelID: String) async throws -> [String] {
        guard let client else { throw URLError(.notConnectedToInternet) }
        let current = generation
        var result: [String] = []
        for item in items {
            guard validStagedURL(item) else { throw CocoaError(.fileReadInvalidFileName) }
            let key = "\(channelID):\(item.id.uuidString)"
            if let id = uploaded[key] { result.append(id); continue }
            let files = try await client.uploadFile(item.url, in: channelID)
            guard current == generation, let file = files.first else { throw CancellationError() }
            uploaded[key] = file.id
            if let accountID, let indexURL { saveIndex(to: indexURL, for: accountID) }
            result.append(file.id)
        }
        return result
    }

    private func validStagedURL(_ item: StagedAttachment) -> Bool {
        guard let support else { return false }
        return item.url.deletingLastPathComponent().standardizedFileURL.path == support.appending(path: "Staging").appending(component: item.id.uuidString, directoryHint: .isDirectory).standardizedFileURL.path
    }

    func detachStaged(_ items: [StagedAttachment], for key: String) {
        let ids = Set(items.map(\.id))
        staging[key]?.removeAll { ids.contains($0.id) }
        if let accountID, let indexURL { saveIndex(to: indexURL, for: accountID) }
    }

    func discardSubmitted(_ items: [StagedAttachment]) {
        for item in items where validStagedURL(item) {
            try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent())
            uploaded = uploaded.filter { !$0.key.hasSuffix(":" + item.id.uuidString) }
        }
        changed()
    }

    func removeStaged(_ items: [StagedAttachment], for key: String) {
        detachStaged(items, for: key); discardSubmitted(items)
    }
}
