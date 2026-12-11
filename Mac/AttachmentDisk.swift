import Foundation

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
        let records = try query("SELECT id, record FROM attachment_files WHERE record IS NOT NULL") {
            ($0.text(0), try $0.decode(AttachmentRecord.self, 1))
        }
        let details = try query("SELECT id, details FROM attachment_files WHERE details IS NOT NULL") {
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

    func storeAttachmentRecords(_ records: [AttachmentRecord]) throws {
        try transaction {
            for record in records {
                try execute("""
                    INSERT INTO attachment_files(id, record) VALUES (?, ?)
                    ON CONFLICT(id) DO UPDATE SET record = excluded.record
                    """, [.text(record.id), try .encoded(record)])
            }
        }
    }

    func storeAttachmentDetails(_ info: AttachmentInfo, for id: String) throws {
        try execute("""
            INSERT INTO attachment_files(id, details) VALUES (?, ?)
            ON CONFLICT(id) DO UPDATE SET details = excluded.details
            """, [.text(id), try .encoded(info)])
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
