import Foundation
import MFlowCore

struct StoredAttachments {
    var records: [String: AttachmentRecord]
    var details: [String: AttachmentInfo]
    var staging: [String: [StagedAttachment]]
}

extension WorkspaceDatabase {
    static let attachmentSchema = """
        CREATE TABLE attachment_files (
            id TEXT PRIMARY KEY NOT NULL,
            record BLOB,
            details BLOB
        );
        CREATE TABLE staged_attachments (
            position INTEGER PRIMARY KEY,
            id TEXT NOT NULL UNIQUE,
            composer TEXT NOT NULL,
            file BLOB NOT NULL
        );
        CREATE TABLE attachment_uploads (
            staged_id TEXT NOT NULL,
            channel_id TEXT NOT NULL,
            file_id TEXT NOT NULL,
            PRIMARY KEY (staged_id, channel_id)
        );
        """

    func loadAttachments() throws -> StoredAttachments {
        let records = try query("SELECT id, record FROM attachment_files WHERE record IS NOT NULL ORDER BY created DESC, id DESC LIMIT 120") {
            ($0.text(0), try $0.decode(AttachmentRecord.self, 1))
        }
        let details = try query("SELECT id, summary FROM attachment_files WHERE summary IS NOT NULL") {
            ($0.text(0), try $0.decode(AttachmentInfo.self, 1))
        }
        // Insertion order is the order the user chose for multiple attachments on a draft.
        let staged = try query("SELECT composer, file FROM staged_attachments ORDER BY position") {
            ($0.text(0), try $0.decode(StagedAttachment.self, 1))
        }
        var staging: [String: [StagedAttachment]] = [:]
        for (key, file) in staged { staging[key, default: []].append(file) }
        return StoredAttachments(records: Dictionary(uniqueKeysWithValues: records),
                                 details: Dictionary(uniqueKeysWithValues: details), staging: staging)
    }

    static let librarySchema = """
        ALTER TABLE attachment_files RENAME TO old_files;
        CREATE TABLE attachment_files (
            key INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL, record BLOB, details BLOB, summary BLOB,
            created REAL, channel TEXT, sender TEXT, post TEXT, kind TEXT, pdf INTEGER
        );
        INSERT INTO attachment_files(id,record,details) SELECT id,record,details FROM old_files;
        DROP TABLE old_files;
        CREATE INDEX file_summary ON attachment_files(id,summary) WHERE summary IS NOT NULL;
        CREATE INDEX file_date ON attachment_files(created DESC,id DESC);
        CREATE INDEX file_channel ON attachment_files(channel,created DESC,id DESC);
        CREATE INDEX file_post ON attachment_files(post);
        CREATE INDEX file_sender ON attachment_files(sender);
        CREATE INDEX file_kind ON attachment_files(kind,created DESC,id DESC);
        CREATE VIRTUAL TABLE file_text USING fts5(name, message, content, tokenize='unicode61 remove_diacritics 2');
        CREATE TRIGGER remove_file_text AFTER DELETE ON attachment_files BEGIN
            DELETE FROM file_text WHERE rowid = old.key;
        END;
        CREATE TABLE file_sync (singleton INTEGER PRIMARY KEY, channels TEXT, since TEXT);
        """

    func migrateLibrary() throws {
        try scan("SELECT id,details FROM attachment_files NOT INDEXED WHERE details IS NOT NULL", []) { row in
            let info = try row.decode(AttachmentInfo.self, 1)
            try execute("UPDATE attachment_files SET summary=? WHERE id=?", [try .encoded(info.summary), .text(row.text(0))])
            return true
        }
        try scan("SELECT record FROM attachment_files NOT INDEXED WHERE record IS NOT NULL", []) { row in
            try indexFile(row.decode(AttachmentRecord.self, 0))
            return true
        }
    }

    private func indexFile(_ record: AttachmentRecord) throws {
        let file = record.file
        let info = try attachmentInfo(file.id)
        let kind: LibraryKind
        if file.isImage || info?.isPlot == true { kind = .pictures }
        else if file.isPDF || ["doc","docx","ppt","pptx","odt","odp","key","pages"].contains(file.fileExtension.lowercased()) {
            kind = .documents
        } else { kind = .other }
        try execute("""
            UPDATE attachment_files SET created=?,channel=?,sender=?,post=?,kind=?,pdf=? WHERE id=?
            """, [.real(record.createdAt.timeIntervalSince1970), .text(record.channelID), .text(record.userID),
                  .text(record.postID), .text(kind.rawValue), .integer(file.isPDF ? 1 : 0), .text(file.id)])
        try execute("""
            INSERT OR REPLACE INTO file_text(rowid,name,message,content)
            SELECT key,?,?,? FROM attachment_files WHERE id=?
            """, [.text(file.name), .text(record.message), .text(info?.text ?? ""), .text(file.id)])
    }

    func storeAttachmentRecords(_ records: [AttachmentRecord], onlyMissing: Bool = false) throws {
        try transaction {
            for record in records {
                if onlyMissing, try !query("SELECT 1 FROM attachment_files WHERE id=? AND record IS NOT NULL",
                                           [.text(record.id)], { $0.integer(0) }).isEmpty { continue }
                try execute("""
                    INSERT INTO attachment_files(id, record) VALUES (?, ?)
                    ON CONFLICT(id) DO UPDATE SET record = excluded.record
                    """, [.text(record.id), try .encoded(record)])
                try indexFile(record)
            }
        }
    }

    func attachment(_ id: String) throws -> AttachmentRecord? {
        try query("SELECT record FROM attachment_files WHERE id=? AND record IS NOT NULL", [.text(id)]) {
            try $0.decode(AttachmentRecord.self, 0)
        }.first
    }

    func attachmentInfo(_ id: String) throws -> AttachmentInfo? {
        try query("SELECT details FROM attachment_files WHERE id=? AND details IS NOT NULL", [.text(id)]) {
            try $0.decode(AttachmentInfo.self, 0)
        }.first
    }

    func storeAttachmentDetails(_ info: AttachmentInfo, for id: String) throws {
        try transaction {
            try execute("""
                INSERT INTO attachment_files(id, details, summary) VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET details = excluded.details, summary = excluded.summary
                """, [.text(id), try .encoded(info), try .encoded(info.summary)])
            if let record = try attachment(id) { try indexFile(record) }
        }
    }

    func deleteAttachmentRecords(_ ids: Set<String>) throws {
        try transaction {
            for id in ids { try execute("DELETE FROM attachment_files WHERE id = ?", [.text(id)]) }
        }
    }

    func stage(_ item: StagedAttachment, for key: String) throws {
        try execute("INSERT INTO staged_attachments(id, composer, file) VALUES (?, ?, ?)",
                    [.text(item.id.uuidString), .text(key), try .encoded(item)])
    }

    func uploadedID(for id: UUID, in channel: String) throws -> String? {
        try query("SELECT file_id FROM attachment_uploads WHERE staged_id = ? AND channel_id = ?",
                  [.text(id.uuidString), .text(channel)]) { $0.text(0) }.first
    }

    func storeUpload(_ fileID: String, for id: UUID, in channel: String) throws {
        try execute("INSERT OR REPLACE INTO attachment_uploads(staged_id, channel_id, file_id) VALUES (?, ?, ?)",
                    [.text(id.uuidString), .text(channel), .text(fileID)])
    }

    func discardAttachments(_ ids: Set<UUID>) throws {
        try transaction {
            for id in ids {
                try execute("DELETE FROM staged_attachments WHERE id = ?", [.text(id.uuidString)])
                try execute("DELETE FROM attachment_uploads WHERE staged_id = ?", [.text(id.uuidString)])
            }
        }
    }

    /// A crash can leave bytes or an upload checkpoint after the outbox removal committed.
    /// Staging a new file takes the same write lock when it moves bytes into this directory.
    func removeAbandonedStaging(in directory: URL) throws {
        let fm = FileManager.default
        try transaction {
            var retained = Set(try query("SELECT id FROM staged_attachments") { $0.text(0) })
            for message in try ordered(.outbox, as: QueuedMessage.self) {
                retained.formUnion(message.files.map { $0.id.uuidString })
            }
            let uploads = try query("SELECT DISTINCT staged_id FROM attachment_uploads") { $0.text(0) }
            for id in uploads where !retained.contains(id) {
                try execute("DELETE FROM attachment_uploads WHERE staged_id = ?", [.text(id)])
            }
            guard fm.fileExists(atPath: directory.path) else { return }
            for item in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                let name = item.lastPathComponent
                if UUID(uuidString: name) != nil && !retained.contains(name) { try fm.removeItem(at: item) }
            }
        }
    }
}

enum LibraryKind: String, CaseIterable, Identifiable, Sendable {
    case all = "All", pictures = "Pictures", documents = "Slides and documents", other = "Data and code"
    var id: Self { self }
}

struct LibraryFilter: Hashable, Sendable {
    var text = ""
    var channel = ""
    var sender = ""
    var since: Date?
    var kind = LibraryKind.all
    var remote: Set<String> = []
    var channels: [String]?
    var before: Date?
    var pdfOnly = false
}

struct LibraryPage: Sendable {
    var entries: [AttachmentRecord] = []
    var counts: [LibraryKind: Int] = [:]
    var senders: [String] = []
}

extension WorkspaceDatabase {
    func libraryPage(_ filter: LibraryFilter, limit: Int, offset: Int = 0) throws -> LibraryPage {
        var predicates = ["kind IS NOT NULL"]
        var args: [SQLValue] = []
        if !filter.channel.isEmpty { predicates.append("channel=?"); args.append(.text(filter.channel)) }
        if !filter.sender.isEmpty { predicates.append("sender=?"); args.append(.text(filter.sender)) }
        if let since = filter.since { predicates.append("created>=?"); args.append(.real(since.timeIntervalSince1970)) }
        if let before = filter.before { predicates.append("created<?"); args.append(.real(before.timeIntervalSince1970)) }
        if filter.pdfOnly { predicates.append("pdf=1") }
        if let channels = filter.channels {
            predicates.append("channel IN (SELECT value FROM json_each(?))")
            args.append(.text(String(decoding: try JSONEncoder().encode(channels), as: UTF8.self)))
        }
        let words = filter.text.split { !$0.isLetter && !$0.isNumber }
        if !words.isEmpty {
            let match = words.map { "\"" + $0 + "\"*" }.joined(separator: " AND ")
            var clause = "key IN (SELECT rowid FROM file_text WHERE file_text MATCH ?)"
            args.append(.text(match))
            if !filter.remote.isEmpty {
                clause += " OR id IN (SELECT value FROM json_each(?))"
                args.append(.text(String(decoding: try JSONEncoder().encode(filter.remote), as: UTF8.self)))
            }
            predicates.append("(" + clause + ")")
        }
        var sql = " FROM attachment_files WHERE " + predicates.joined(separator: " AND ")
        var result = LibraryPage()
        if offset == 0 {
            try scan("SELECT kind,count(*)" + sql + " GROUP BY kind", args) { row in
                if let kind = LibraryKind(rawValue: row.text(0)) {
                    result.counts[kind] = Int(row.integer(1))
                    result.counts[.all, default: 0] += Int(row.integer(1))
                }
                return true
            }
            result.senders = try query("SELECT DISTINCT sender FROM attachment_files WHERE sender<>'' ORDER BY sender") { $0.text(0) }
        }
        if filter.kind != .all { sql += " AND kind=?"; args.append(.text(filter.kind.rawValue)) }
        result.entries = try query("SELECT record" + sql + " ORDER BY created DESC,id DESC LIMIT ? OFFSET ?",
                                   args + [.integer(Int64(limit)), .integer(Int64(offset))]) {
            try $0.decode(AttachmentRecord.self, 0)
        }
        return result
    }
}
