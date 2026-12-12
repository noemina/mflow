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
    let previewSources = NSHashTable<AttachmentSourceView>.weakObjects()
    weak var window: NSWindow?
    var selectedID: String?
    var hoveredID: String?
    var selectedFiles: [MMFile] = []
    var hoveredFiles: [MMFile] = []
    @ObservationIgnored private(set) var selectionAtMouseDown: String?
    private(set) var spaceOwner: UUID?
    var previewRequest: AttachmentStore.PreviewRequest?

    func select(_ file: MMFile, among files: [MMFile], owner: UUID? = nil) {
        spaceOwner = owner; selectedID = file.id; selectedFiles = files
    }
    func deselect() {
        selectedID = nil
        selectedFiles = []
    }
    func mouseDown() {
        // A focusable card can gain keyboard focus between mouse-down and
        // recognition of its single-click gesture.
        selectionAtMouseDown = selectedID
        if hoveredID == nil { deselect() }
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
    @ObservationIgnored private var jobs: [String: Task<URL, Error>] = [:]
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
    @ObservationIgnored private var disk: WorkspaceDisk

    struct PreviewRequest {
        let id = UUID()
        let file: MMFile
        let files: [MMFile]
        weak var window: NSWindow?
    }

    init(cacheRoot: URL? = nil, supportRoot: URL? = nil) {
        self.cacheRoot = cacheRoot ?? URL.cachesDirectory.appending(path: "MFlowAttachments")
        self.supportRoot = supportRoot ?? URL.applicationSupportDirectory.appending(path: "MFlowAttachments")
        disk = supportRoot.map { WorkspaceDisk(root: $0.appending(path: ".workspaces")) } ?? WorkspaceDisk()
    }

    func useWorkspaceDisk(_ disk: WorkspaceDisk) {
        self.disk = disk
    }

    func configure(client: MattermostClient?, accountID: String?) {
        self.client = client
        guard self.accountID != accountID else { return }
        for job in jobs.values { job.cancel() }
        jobs = [:]; downloading = []; metadataJobs = []
        removedPosts = []; revokedFiles = []; permittedChannels = nil
        generation = UUID()
        self.accountID = accountID
        records = [:]; details = [:]; localFiles = [:]; failures = [:]; staging = [:]
        windowStates.forEach { $0.resetFocus() }; message = nil
        for panel in pinned { panel.close() }
        pinned = []
        guard let accountID else { return }
        do {
            let stored = try disk.withDatabase(accountID) { try $0.loadAttachments() }
            records = stored.records
            details = stored.details
            staging = stored.staging.mapValues { items in
                items.filter { validStagedURL($0) && FileManager.default.fileExists(atPath: $0.url.path) }
            }
        } catch { message = "Could not load local attachments. \(error.localizedDescription)" }
        if let stagingDirectory {
            do { try disk.withDatabase(accountID) { try $0.removeAbandonedStaging(in: stagingDirectory) } }
            catch { message = "Could not clean up old uploads. \(error.localizedDescription)" }
        }
        for record in records.values {
            if let path = try? cachedURL(record.file), FileManager.default.fileExists(atPath: path.path) { localFiles[record.id] = path }
        }
    }

    func purgeCurrentAccount() {
        purge(keepingStagedFiles: false)
    }

    func purgeCachedAttachments() {
        purge(keepingStagedFiles: true)
    }

    private func purge(keepingStagedFiles: Bool) {
        guard let accountID, Self.safeID(accountID), let support else { return }
        let files = cacheRoot.appending(component: accountID, directoryHint: .isDirectory)
        configure(client: nil, accountID: nil)
        do {
            try disk.withDatabase(accountID) { db in
                try db.transaction {
                    try db.execute("DELETE FROM attachment_files")
                    if !keepingStagedFiles {
                        try db.execute("DELETE FROM staged_attachments")
                        try db.execute("DELETE FROM attachment_uploads")
                    }
                }
            }
        } catch { message = "Could not clear the local file index. \(error.localizedDescription)" }
        let directories = keepingStagedFiles ? [files] : [files, support]
        for directory in directories where FileManager.default.fileExists(atPath: directory.path) {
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
        updateIndex { try $0.deleteAttachmentRecords(ids) }
    }

    private static func safeID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    private var support: URL? {
        guard let accountID, Self.safeID(accountID) else { return nil }
        return supportRoot.appending(component: accountID, directoryHint: .isDirectory)
    }

    // The legacy JSON index used Staging/. Only the SQLite-owned directory is swept on open.
    private var stagingDirectory: URL? { support?.appending(path: "StagedFiles") }

    private func updateIndex(_ body: @escaping @Sendable (WorkspaceDatabase) throws -> Void) {
        guard let accountID else { return }
        let session = generation
        disk.enqueueWrite(accountID, body) { [weak self] error in
            guard let self, generation == session else { return }
            message = "Could not update the local file index. \(error.localizedDescription)"
        }
    }

    func ingest(_ posts: [MMPost]) {
        var changed: [AttachmentRecord] = []
        for post in posts where canRead(post: post.id, channel: post.channelID) {
            for file in post.files {
                revokedFiles.remove(file.id)
                let record = AttachmentRecord(file: file, postID: post.id, channelID: post.channelID,
                                              userID: post.userID, createdAt: post.createdAt, message: post.message)
                if records[file.id] != record {
                    records[file.id] = record
                    changed.append(record)
                }
            }
        }
        if !changed.isEmpty { updateIndex { [changed] in try $0.storeAttachmentRecords(changed) } }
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
                let record = AttachmentRecord(file: file, postID: post.id, channelID: post.channelID,
                                              userID: post.userID, createdAt: post.createdAt, message: post.message)
                records[id] = record
                updateIndex { try $0.storeAttachmentRecords([record]) }
            } catch { if current == generation { failures[id] = error.localizedDescription } }
            if current == generation { metadataJobs.remove(id) }
        }
    }

    func files(for post: MMPost) -> [MMFile] {
        guard !post.fileIDs.isEmpty || !post.files.isEmpty else { return [] }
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
        let added = found.filter { records[$0.id] != $0 }
        for entry in added { revokedFiles.remove(entry.id); records[entry.id] = entry }
        if !added.isEmpty { updateIndex { try $0.storeAttachmentRecords(added) } }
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
        updateIndex { try $0.storeAttachmentDetails(info, for: file.id) }
        if file.isPDF && info.pageCount != nil {
            Task {
                let pages = await AttachmentRenderer.extractText(url)
                guard current == generation, !revokedFiles.contains(file.id) else { return }
                guard var detailsWithText = details[file.id] else { return }
                detailsWithText.textPages = pages
                details[file.id] = detailsWithText
                updateIndex { [detailsWithText] in try $0.storeAttachmentDetails(detailsWithText, for: file.id) }
                if let accountID, let record = records[file.id] {
                    WorkspaceIntegration.shared.indexAttachment(id: file.id, name: file.name, text: pages.joined(separator: "\n"),
                                                                 channel: record.channelID, post: record.postID, account: accountID)
                }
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
        guard let accountID, let stagingDirectory else { throw URLError(.userAuthenticationRequired) }
        let current = generation
        let fm = FileManager.default
        for source in urls {
            guard source.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
            let scope = source.startAccessingSecurityScopedResource()
            defer { if scope { source.stopAccessingSecurityScopedResource() } }
            let properties = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard properties.isRegularFile == true, properties.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
            let id = UUID()
            let dir = stagingDirectory.appending(component: id.uuidString)
            let url = dir.appending(component: source.lastPathComponent)
            try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: stagingDirectory, create: true)
            defer { try? fm.removeItem(at: work) }
            let copy = work.appending(component: source.lastPathComponent)
            try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: source, to: copy) }.value
            let info = await AttachmentRenderer.shared.inspect(copy, pdf: copy.pathExtension.lowercased() == "pdf")
            guard current == generation else { throw CancellationError() }
            let item = StagedAttachment(id: id, url: url, name: source.lastPathComponent, size: Int64(properties.fileSize ?? 0), pageCount: info.pageCount)
            do {
                try disk.withDatabase(accountID) { db in
                    try db.transaction {
                        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                        try fm.moveItem(at: copy, to: url)
                        try db.stage(item, for: key)
                    }
                }
                staging[key, default: []].append(item)
            } catch { try? fm.removeItem(at: dir); throw error }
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
        guard let client, let accountID else { throw URLError(.notConnectedToInternet) }
        let current = generation
        var result: [String] = []
        for item in items {
            guard validStagedURL(item) else { throw CocoaError(.fileReadInvalidFileName) }
            if let id = try disk.withDatabase(accountID, { try $0.uploadedID(for: item.id, in: channelID) }) {
                result.append(id)
                continue
            }
            let files = try await client.uploadFile(item.url, in: channelID)
            guard current == generation, let file = files.first else { throw CancellationError() }
            try disk.withDatabase(accountID) { try $0.storeUpload(file.id, for: item.id, in: channelID) }
            result.append(file.id)
        }
        return result
    }

    private func validStagedURL(_ item: StagedAttachment) -> Bool {
        guard let stagingDirectory else { return false }
        return item.url.deletingLastPathComponent().standardizedFileURL.path == stagingDirectory.appending(component: item.id.uuidString, directoryHint: .isDirectory).standardizedFileURL.path
    }

    /// Called after the outbox transaction transferred ownership of these files.
    func didEnqueue(_ items: [StagedAttachment], for key: String) {
        let ids = Set(items.map(\.id))
        staging[key]?.removeAll { ids.contains($0.id) }
    }

    @discardableResult func discardSubmitted(_ items: [StagedAttachment]) -> Bool {
        let files = items.filter { validStagedURL($0) }
        guard !files.isEmpty, let accountID else { return true }
        do {
            try disk.withDatabase(accountID) { try $0.discardAttachments(Set(files.map(\.id))) }
        } catch {
            message = "Could not clear staged attachments. \(error.localizedDescription)"
            return false
        }
        for item in files where FileManager.default.fileExists(atPath: item.url.path) {
            do { try FileManager.default.removeItem(at: item.url.deletingLastPathComponent()) }
            catch { message = "Could not remove \(item.name). \(error.localizedDescription)" }
        }
        return true
    }

    func removeStaged(_ items: [StagedAttachment], for key: String) {
        if discardSubmitted(items) { didEnqueue(items, for: key) }
    }
}
