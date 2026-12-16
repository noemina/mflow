import SwiftUI

struct PublishedRelease: Identifiable {
    let id: String
    let version: AppVersion
    let notes: String
    var page: URL { URL(string: "https://github.com/paulgessinger/mflow/releases/tag/\(id)")! }

    private struct Record: Decodable {
        let tag_name: String
        let body: String?
        let draft, prerelease: Bool
    }

    static func decode(_ data: Data) throws -> [Self] {
        try JSONDecoder().decode([Record].self, from: data).compactMap { record in
            guard !record.draft, !record.prerelease, let version = AppVersion(tag: record.tag_name) else { return nil }
            return Self(id: record.tag_name, version: version, notes: record.body ?? "")
        }.sorted { $0.version > $1.version }
    }

    static func fetch(page: Int) async throws -> (entries: [Self], more: Bool) {
        let url = URL(string: "https://api.github.com/repos/paulgessinger/mflow/releases?per_page=30&page=\(page)")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return (try decode(data), http.value(forHTTPHeaderField: "Link")?.contains("rel=\"next\"") == true)
    }
}

struct ReleaseHistoryView: View {
    @State private var entries: [PublishedRelease] = []
    @State private var page = 1
    @State private var more = true
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(entries) { entry in
                    HStack {
                        Text("MFlow \(entry.version.description)").font(.title2.bold())
                        Spacer()
                        Link("GitHub ↗", destination: entry.page)
                            .contextMenu { CopyLinkButton(url: entry.page) }
                    }
                    Text(markdown(entry.notes)).textSelection(.enabled).lineSpacing(4)
                    Divider()
                }
                if loading {
                    ProgressView().frame(maxWidth: .infinity)
                } else if failed {
                    Text("Couldn’t load release notes from GitHub.")
                    Button("Try Again") { Task { await load() } }
                } else if more {
                    Button("Load Older Releases") { Task { await load() } }
                } else if entries.isEmpty {
                    Text("No releases yet.")
                }
            }.padding(24)
        }
        .frame(minWidth: 400, minHeight: 300)
        .task { if entries.isEmpty { await load() } }
        .environment(\.openURL, OpenURLAction { $0.scheme == "https" ? .systemAction : .discarded })
    }

    private func markdown(_ source: String) -> AttributedString {
        let text = source.replacingOccurrences(of: #"(?m)^[-*] "#, with: "• ", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^#{1,6} (.+)$"#, with: "**$1**", options: .regularExpression)
        return (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(source)
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await PublishedRelease.fetch(page: page)
            let seen = Set(entries.map(\.id))
            entries += result.entries.filter { !seen.contains($0.id) }
            page += 1
            more = result.more
            failed = false
        } catch { failed = true }
    }
}
