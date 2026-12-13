import Foundation
import MFlowCore

/// Per-account disk storage. All filesystem work is isolated from the UI actor.
/// Thumbnail cost is the encoded file size. Neither budget includes the upload outbox.
actor AttachmentCache {
    enum Kind: String, Sendable {
        case thumbnail, preview, original

        var budget: Kind { self == .preview ? .thumbnail : self }
    }

    struct Policy: Sendable {
        let limit: Int64
        let trimTo: Int64
        let maxIdle: TimeInterval

        static let thumbnails = Policy(limit: 128 << 20, trimTo: 100 << 20, maxIdle: 30 * 86_400)
        static let originals = Policy(limit: 512 << 20, trimTo: 400 << 20, maxIdle: 7 * 86_400)
    }

    fileprivate struct Key: Hashable, Sendable {
        let kind: Kind
        let id: String
    }

    /// A caller may keep the file open until release. Explicit permission revocation overrides leases.
    struct Lease: Sendable {
        let url: URL
        fileprivate let key: Key
        fileprivate let token: UUID
    }

    private struct Entry {
        let url: URL
        let bytes: Int64
        var accessed: Date
        var leases = Set<UUID>()
    }

    private let directory: URL
    private let accountID: String
    private let thumbnails: Policy
    private let originals: Policy
    private let now: @Sendable () -> Date
    private let onEviction: @Sendable (Kind, String, URL) -> Void
    private let fm = FileManager.default
    private var loaded = false
    private var invalidated = false
    private var entries: [Key: Entry] = [:]
    private var trimming = Set<Kind>()
    private var lastSweep = Date.distantPast

    init(root: URL, accountID: String, thumbnails: Policy = .thumbnails, originals: Policy = .originals,
         now: @escaping @Sendable () -> Date = { .now },
         onEviction: @escaping @Sendable (Kind, String, URL) -> Void = { _, _, _ in }) {
        self.directory = root.appending(component: accountID, directoryHint: .isDirectory)
        self.accountID = accountID
        self.thumbnails = thumbnails
        self.originals = originals
        self.now = now
        self.onEviction = onEviction
    }

    func transferFile() throws -> AttachmentTransferFile {
        try prepare()
        return AttachmentTransferFile(url: try scratchURL())
    }

    private func scratchURL() throws -> URL {
        let scratch = directory.appending(component: ".incoming", directoryHint: .isDirectory)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        return scratch.appending(component: UUID().uuidString)
    }

    func acquire(_ kind: Kind, file: MMFile) throws -> Lease? {
        let key = try checkedKey(kind, file)
        try prepare()
        guard let entry = entries[key] else { return nil }
        guard fm.fileExists(atPath: entry.url.path) else {
            entries[key] = nil
            onEviction(key.kind, key.id, entry.url)
            return nil
        }
        let date = now()
        if entry.leases.isEmpty && date.timeIntervalSince(entry.accessed) >= policy(kind).maxIdle {
            try erase(key)
            return nil
        }
        return try lease(key, entry: entry, date: date)
    }

    /// Publishes a complete immutable file atomically. The caller continues to own the source.
    func store(_ kind: Kind, file: MMFile, copying source: URL) throws -> Lease {
        if let existing = try acquire(kind, file: file) { return existing }
        let key = try checkedKey(kind, file)
        let destination: URL
        switch kind {
        case .thumbnail, .preview:
            destination = directory.appending(component: ".thumbnails").appending(component: file.id + "." + kind.rawValue)
        case .original:
            let name = (file.name as NSString).lastPathComponent
            guard !name.isEmpty, name != ".", name != "..", !name.contains("\0") else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            destination = directory.appending(component: file.id).appending(component: name)
        }
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let bytes = values.fileSize else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        // Put in-progress writes outside both cache namespaces. Never serve a half-written original.
        let staged = try scratchURL()
        defer { try? fm.removeItem(at: staged) }
        try fm.copyItem(at: source, to: staged)
        let date = now()
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: staged.path)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: staged, to: destination)
        let token = UUID()
        entries[key] = Entry(url: destination, bytes: Int64(bytes), accessed: date, leases: [token])
        do {
            try trim(kind)
        } catch {
            entries[key]?.leases.remove(token)
            throw error
        }
        return Lease(url: destination, key: key, token: token)
    }

    func release(_ lease: Lease) {
        guard !invalidated, entries[lease.key]?.leases.remove(lease.token) != nil,
              let entry = entries[lease.key], entry.leases.isEmpty else { return }
        let kind = lease.key.kind
        if entry.bytes > policy(kind).limit || now().timeIntervalSince(entry.accessed) >= policy(kind).maxIdle {
            try? erase(lease.key)
        }
        if trimming.contains(kind.budget) { try? trim(kind) }
    }

    func remove(fileID: String) throws {
        try checkSession()
        guard Self.safeID(fileID) else { throw MattermostError.invalidIdentifier }
        // Also works before the first access: revocation does not require scanning the whole cache.
        try removeIfPresent(directory.appending(component: fileID))
        entries[Key(kind: .original, id: fileID)] = nil
        for kind in [Kind.thumbnail, .preview] {
            try removeIfPresent(directory.appending(component: ".thumbnails").appending(component: fileID + "." + kind.rawValue))
            entries[Key(kind: kind, id: fileID)] = nil
        }
    }

    func invalidate() {
        invalidated = true
        entries.removeAll()
    }

    func purge() throws {
        guard Self.safeID(accountID) else { throw MattermostError.invalidIdentifier }
        guard !invalidated else { return }
        invalidate()
        try removeIfPresent(directory)
    }

    func sweep() throws {
        try checkSession()
        if !loaded { try load() }
        let date = now()
        for (key, entry) in entries where entry.leases.isEmpty {
            let rule = policy(key.kind)
            if entry.bytes > rule.limit || date.timeIntervalSince(entry.accessed) >= rule.maxIdle { try erase(key) }
        }
        for kind in [Kind.thumbnail, .original] { try trim(kind) }
        lastSweep = date
    }

    private func policy(_ kind: Kind) -> Policy { kind.budget == .thumbnail ? thumbnails : originals }

    private func trim(_ requested: Kind) throws {
        let kind = requested.budget
        let rule = policy(kind)
        // Oversized files are temporary and cannot displace reusable entries in this budget.
        let candidates = entries.filter { $0.key.kind.budget == kind && $0.value.bytes <= rule.limit }
        var total = candidates.values.reduce(Int64(0)) { $0 + $1.bytes }
        if total > rule.limit { trimming.insert(kind) }
        guard trimming.contains(kind) else { return }
        let idle = candidates.filter { $0.value.leases.isEmpty }.sorted {
            ($0.value.accessed, $0.key.id) < ($1.value.accessed, $1.key.id)
        }
        for (key, entry) in idle {
            if total <= rule.trimTo { break }
            try erase(key)
            total -= entry.bytes
        }
        if total <= rule.trimTo { trimming.remove(kind) }
    }

    private func lease(_ key: Key, entry: Entry, date: Date) throws -> Lease {
        let token = UUID()
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: entry.url.path)
        entries[key]?.accessed = date
        entries[key]?.leases.insert(token)
        return Lease(url: entry.url, key: key, token: token)
    }

    private func erase(_ key: Key) throws {
        guard let entry = entries[key] else { return }
        try removeIfPresent(key.kind == .original ? entry.url.deletingLastPathComponent() : entry.url)
        entries[key] = nil
        onEviction(key.kind, key.id, entry.url)
    }

    private func removeIfPresent(_ url: URL) throws {
        do { try fm.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }

    private static func safeID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    private func checkedKey(_ kind: Kind, _ file: MMFile) throws -> Key {
        guard Self.safeID(file.id) else { throw MattermostError.invalidIdentifier }
        return Key(kind: kind, id: file.id)
    }

    private func checkSession() throws {
        guard !invalidated, !Task.isCancelled else { throw CancellationError() }
        guard Self.safeID(accountID) else { throw MattermostError.invalidIdentifier }
    }

    private func prepare() throws {
        try checkSession()
        if !loaded || now().timeIntervalSince(lastSweep) >= 3600 { try sweep() }
    }

    private func load() throws {
        var found: [Key: Entry] = [:]
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        if fm.fileExists(atPath: directory.path) {
            for folder in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
                if folder.lastPathComponent == ".incoming" {
                    try removeIfPresent(folder)
                    continue
                }
                let folderInfo = try folder.resourceValues(forKeys: keys)
                guard folderInfo.isDirectory == true, folderInfo.isSymbolicLink != true else { continue }
                let isThumbnail = folder.lastPathComponent == ".thumbnails"
                guard isThumbnail || Self.safeID(folder.lastPathComponent) else { continue }
                for url in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)) {
                    let id = isThumbnail ? url.deletingPathExtension().lastPathComponent : folder.lastPathComponent
                    guard Self.safeID(id) else { continue }
                    let kind: Kind
                    if isThumbnail {
                        guard let derivative = Kind(rawValue: url.pathExtension), derivative != .original else { continue }
                        kind = derivative
                    } else {
                        kind = .original
                    }
                    let info = try url.resourceValues(forKeys: keys)
                    guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize else { continue }
                    let key = Key(kind: kind, id: id)
                    let entry = Entry(url: url, bytes: Int64(size), accessed: info.contentModificationDate ?? .distantPast)
                    // A file ID denotes one immutable original, even if a legacy entry had multiple names.
                    if let previous = found[key] {
                        if previous.accessed > entry.accessed { try removeIfPresent(url); continue }
                        try removeIfPresent(previous.url)
                    }
                    found[key] = entry
                }
            }
        }
        entries = found
        loaded = true
    }
}
