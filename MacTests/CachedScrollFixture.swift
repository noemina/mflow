#if MFLOW_CACHED_SCROLL_BENCHMARK && MFLOW_TRANSCRIPT_BENCHMARK
import Foundation
import SQLite3
import XCTest
@testable import MFlow
@testable import MFlowCore

/// Opt-in only. The benchmark receives new posts containing generated text,
/// users and PNGs. No account, message, filename or attachment bytes leave the reader.
enum CachedScrollFixture {
    private struct Row {
        let text: String
        let grouped: Bool
        let imageHeight: Int?
        let knownAspect: Bool
    }

    // Keep word lengths, line breaks and the cost of common inline markup.
    // Generate every character of the replacement, including link targets.
    private static func replacement(_ source: String, seed: Int) -> String {
        let letters = Array("thequickbrownfoxjumpsoveralazydog")
        var index = seed
        return source.components(separatedBy: .newlines).map { line in
            line.split(whereSeparator: \.isWhitespace).map { word -> String in
                if word.contains("://") {
                    return "https://example.invalid/" + String(repeating: "a", count: max(1, word.count - 24))
                }
                let mark = word.hasPrefix("`") ? "`" : word.hasPrefix("**") ? "**" : ""
                var result = mark
                for _ in 0..<max(1, word.count - 2 * mark.count) {
                    index = (index &* 1664525 &+ 1013904223) & 0x7fffffff
                    result.append(letters[index % letters.count])
                }
                return result + mark
            }.joined(separator: " ")
        }.joined(separator: "\n")
    }

    private static func read(_ url: URL) -> [[Row]] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        // Only use the indexed summary for the aspect ratio. No preview file access.
        let sql = """
            SELECT p.payload, a.summary FROM posts p
            LEFT JOIN attachment_files a ON a.id = json_extract(CAST(p.payload AS TEXT), '$.file_ids[0]')
            WHERE p.in_timeline = 1 ORDER BY p.channel, p.created, p.id
            """
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { return [] }
        let decoder = JSONDecoder()
        func decode<T: Decodable>(_ type: T.Type, at index: Int32) -> T? {
            guard let ptr = sqlite3_column_blob(query, index) else { return nil }
            return try? decoder.decode(type, from: Data(bytes: ptr, count: Int(sqlite3_column_bytes(query, index))))
        }
        var groups = [[Row]]()
        var prior: MMPost?
        var status = sqlite3_step(query)
        while status == SQLITE_ROW {
            defer { status = sqlite3_step(query) }
            guard let post = decode(MMPost.self, at: 0), !post.isDeleted, post.rootID.isEmpty,
                  post.type.isEmpty, !post.message.isEmpty || post.files.contains(where: \.isImage) else { continue }
            let image = post.files.first(where: \.isImage)
            let summary = image?.id == post.fileIDs.first && image != nil ? decode(AttachmentInfo.self, at: 1) : nil
            let ratio = image?.imageAspectRatio ?? summary?.aspect
            let height = image.map { _ in Int((1024 / max(0.75, min(3, ratio ?? 4.0 / 3))).rounded()) }
            if prior?.channelID != post.channelID { groups.append([]) }
            let text = replacement(post.message, seed: groups[groups.count - 1].count + groups.count * 100)
            groups[groups.count - 1].append(Row(text: text, grouped: post.groups(with: prior),
                                                imageHeight: height, knownAspect: ratio != nil))
            prior = post
        }
        return status == SQLITE_DONE ? groups : []
    }

    static func workloads() throws -> [(String, [MMPost])] {
        let root = URL.applicationSupportDirectory.appending(path: "MFlow/Workspaces")
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let scoped = try entries.filter { $0.lastPathComponent.hasPrefix("server-") }.flatMap {
            try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
        }
        let sources = (entries + scoped).filter { $0.pathExtension == "sqlite" }.sorted { $0.path < $1.path }
        let groups = sources.flatMap(read)
        // Four recent contiguous blocks per workload, preserving order within each.
        let blocks = groups.filter { $0.count >= 25 }.map { Array($0.suffix(25)) }
        guard blocks.count >= 4 else { throw XCTSkip("Need four cached conversations with 25 messages each") }
        func images(_ rows: [Row]) -> Int { rows.filter { $0.imageHeight != nil }.count }
        let mean = Double(blocks.map(images).reduce(0, +)) / Double(blocks.count)
        let mixed = blocks.sorted { abs(Double(images($0)) - mean) < abs(Double(images($1)) - mean) }
        let rich = blocks.sorted { images($0) < images($1) }
        guard rich.suffix(4).map(images).reduce(0, +) >= 8 else {
            throw XCTSkip("Need at least eight image posts across the four image-rich blocks")
        }
        func make(_ label: String, _ blocks: [[Row]]) throws -> (String, [MMPost]) {
            let rows = blocks.flatMap { $0 }
            var author = "sam"
            let posts: [MMPost] = try PresentationFixture.decode(rows.enumerated().map { i, row in
                if !row.grouped || i.isMultiple(of: 25) { author = author == "alex" ? "sam" : "alex" }
                var files: [[String: Any]] = []
                if let height = row.imageHeight {
                    var file = PresentationFixture.file("\(label)sample\(i)", "sample.png")
                    file["width"] = 1024
                    file["height"] = height
                    files.append(file)
                }
                return PresentationFixture.post("\(label)row\(i)", author, row.text, i, in: "dm", files: files)
            })
            let grouped = zip(posts, posts.dropFirst()).filter { $1.groups(with: $0) }.count
            print("Transcript scroll dataset=\(label) rows=\(posts.count) grouped=\(grouped) multiline=\(rows.filter { $0.text.contains("\n") }.count) images=\(images(rows)) knownAspect=\(rows.filter(\.knownAspect).count)")
            return (label, posts)
        }
        return try [make("mixed", Array(mixed.prefix(4))), make("images", Array(rich.suffix(4)))]
    }
}
#endif
