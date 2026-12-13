import Foundation
import SQLite3

enum SQLValue {
    case text(String), integer(Int64), real(Double), blob(Data), null

    static func encoded<T: Encodable>(_ value: T) throws -> Self {
        let encoder = JSONEncoder()
        // Stable bytes let SQLite skip rewriting records whose content did not change.
        encoder.outputFormatting = [.sortedKeys]
        return try .blob(encoder.encode(value))
    }

    fileprivate func bind(to statement: OpaquePointer, at index: Int32) -> Int32 {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch self {
        case let .text(text):
            return text.withCString { sqlite3_bind_text64(statement, index, $0, UInt64(text.utf8.count), transient, UInt8(SQLITE_UTF8)) }
        case let .integer(value):
            return sqlite3_bind_int64(statement, index, value)
        case let .real(value):
            return sqlite3_bind_double(statement, index, value)
        case let .blob(data):
            if data.isEmpty { return sqlite3_bind_zeroblob(statement, index, 0) }
            return data.withUnsafeBytes {
                sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), transient)
            }
        case .null:
            return sqlite3_bind_null(statement, index)
        }
    }
}

/// Columns are valid only during the current query callback.
struct SQLRow {
    fileprivate let statement: OpaquePointer

    func text(_ index: Int32) -> String {
        guard let start = sqlite3_column_text(statement, index) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, index))
        return String(decoding: UnsafeBufferPointer(start: start, count: count), as: UTF8.self)
    }

    func integer(_ index: Int32) -> Int64 { sqlite3_column_int64(statement, index) }

    func blob(_ index: Int32) -> Data {
        guard let start = sqlite3_column_blob(statement, index) else { return Data() }
        return Data(bytes: start, count: Int(sqlite3_column_bytes(statement, index)))
    }

    func decode<T: Decodable>(_ type: T.Type, _ index: Int32) throws -> T {
        try JSONDecoder().decode(type, from: blob(index))
    }
}

/// A connection is used exclusively on its WorkspaceDisk queue.
final class WorkspaceDatabase {
    private let handle: OpaquePointer
    private static let errorDomain = "MFlow.WorkspaceDatabase"

    init(at url: URL) throws {
        var connection: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard code == SQLITE_OK, let connection else {
            let detail = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open local database."
            sqlite3_close(connection)
            throw NSError(domain: Self.errorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: detail])
        }
        handle = connection
        sqlite3_busy_timeout(handle, 5000)
        let version = try query("PRAGMA user_version") { $0.integer(0) }.first
        switch version {
        case 0:
            try script("PRAGMA journal_mode = WAL")
            try transaction {
                // Another connection may have created the schema while this writer waited.
                guard try query("PRAGMA user_version", [], { $0.integer(0) }).first == 0 else { return }
                try script(Self.workspaceSchema)
                try script(Self.attachmentSchema)
                try script("PRAGMA user_version = 1")
            }
        case 1, 2, 3: break
        default:
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "The workspace was saved by a newer version of MFlow."])
        }
        if version != 3 {
            try transaction {
                switch try query("PRAGMA user_version", [], { $0.integer(0) }).first {
                case 1:
                    try script(Self.librarySchema)
                    try migrateLibrary()
                case 2:
                    // Earlier builds of the file index shipped different columns under version 2.
                    let columns = try query("PRAGMA table_info(attachment_files)") { $0.text(1) }
                    if !columns.contains("summary") {
                        try execute("ALTER TABLE attachment_files ADD COLUMN summary BLOB")
                        try execute("CREATE INDEX file_summary ON attachment_files(id,summary) WHERE summary IS NOT NULL")
                    }
                    if !columns.contains("pdf") {
                        try execute("ALTER TABLE attachment_files ADD COLUMN pdf INTEGER")
                    }
                    if !columns.contains("summary") || !columns.contains("pdf") { try migrateLibrary() }
                default: return
                }
                try script("PRAGMA user_version = 3")
            }
        }
    }

    deinit { sqlite3_close(handle) }

    private func error(_ code: Int32) -> NSError {
        NSError(domain: Self.errorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
    }

    private func script(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        if code != SQLITE_OK { throw error(code) }
    }

    func execute(_ sql: String, _ bindings: [SQLValue] = []) throws {
        try scan(sql, bindings) { _ in true }
    }

    func query<T>(_ sql: String, _ bindings: [SQLValue] = [], _ row: (SQLRow) throws -> T) throws -> [T] {
        var results: [T] = []
        try scan(sql, bindings) {
            results.append(try row($0))
            return true
        }
        return results
    }

    /// Returning false from visit stops the query without materializing further rows.
    func scan(_ sql: String, _ bindings: [SQLValue], _ visit: (SQLRow) throws -> Bool) throws {
        var statement: OpaquePointer?
        let prepare = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepare == SQLITE_OK, let statement else { throw error(prepare) }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in bindings.enumerated() {
            let code = value.bind(to: statement, at: Int32(offset + 1))
            if code != SQLITE_OK { throw error(code) }
        }
        while true {
            let code = sqlite3_step(statement)
            switch code {
            case SQLITE_ROW: if try !visit(SQLRow(statement: statement)) { return }
            case SQLITE_DONE: return
            default: throw error(code)
            }
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
