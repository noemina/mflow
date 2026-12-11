import MFlowCore
import SwiftUI

struct AttachmentLibrary: View {
    let store: AttachmentStore
    @Environment(\.attachmentWindow) private var state
    let channels: [MMChannel]
    let users: [String: MMUser]
    var channelID: String? = nil
    var initialFileID: String? = nil
    let jump: (String, String) -> Void
    let forward: (URL) -> Void

    private enum Kind: String, CaseIterable, Identifiable {
        case all = "All", plots = "Plots", documents = "Slides and documents", images = "Images", other = "Data and code"
        var id: Self { self }
    }
    private enum Period: String, CaseIterable, Identifiable {
        case all = "Any date", week = "Last 7 days", month = "Last 30 days"
        var id: Self { self }
        var since: Date? {
            switch self {
            case .all: nil
            case .week: Calendar.current.date(byAdding: .day, value: -7, to: Date())
            case .month: Calendar.current.date(byAdding: .day, value: -30, to: Date())
            }
        }
    }

    @State private var query = ""
    @State private var kind = Kind.all
    @State private var period = Period.all
    @State private var sender = ""
    @State private var conversation = ""
    @State private var list = false
    @State private var selection: String?
    @State private var inspector = false
    @State private var remoteIDs: Set<String> = []
    @State private var nextPage = 0
    @State private var more = false
    @State private var loading = false
    @State private var failure: String?

    private var terms: String {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = channels.first { $0.id == (channelID ?? conversation) }
        var parts = [text]
        if let scope, !["D", "G"].contains(scope.type) { parts.append("in:" + scope.name) }
        if let username = users[sender]?.username, !sender.isEmpty { parts.append("from:" + username) }
        if let since = period.since { parts.append("after:" + since.ISO8601Format(.iso8601.year().month().day().dateSeparator(.dash))) }
        let result = parts.filter { !$0.isEmpty }.joined(separator: " ")
        return result.isEmpty ? "after:1970-01-01" : result
    }

    private var matches: [AttachmentRecord] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let scope = channelID ?? conversation
        return store.records.values.filter { record in
            guard scope.isEmpty || record.channelID == scope,
                  sender.isEmpty || record.userID == sender,
                  period.since.map({ record.createdAt >= $0 }) ?? true else { return false }
            if words.isEmpty || remoteIDs.contains(record.id) { return true }
            let name = record.file.name.lowercased()
            let text = store.details[record.id]?.text.lowercased() ?? ""
            return words.allSatisfy { name.contains($0) || text.contains($0) }
        }.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
    }

    private func includes(_ item: AttachmentRecord, kind: Kind) -> Bool {
        switch kind {
        case .all: true
        case .plots: item.file.isImage || store.info(for: item.file)?.pageCount == 1
        case .documents: item.file.isPDF && store.info(for: item.file)?.pageCount != 1 ||
            ["doc", "docx", "ppt", "pptx", "odt", "odp", "key", "pages"].contains(item.file.fileExtension.lowercased())
        case .images: item.file.isImage
        case .other: !includes(item, kind: .documents) && !item.file.isImage && !item.file.isPDF
        }
    }

    var body: some View {
        HSplitView {
            gallery.frame(minWidth: 300)
            if inspector, let selection, let entry = store.records[selection] {
                detail(entry, files: matches.filter { includes($0, kind: kind) }.map(\.file))
                    .frame(minWidth: 215, idealWidth: 265, maxWidth: 320)
            }
        }.onChange(of: initialFileID, initial: true) {
            if let id = initialFileID { selection = id; inspector = true }
        }
    }

    private var gallery: some View {
        let matches = matches
        let entries = matches.filter { includes($0, kind: kind) }
        return VStack(alignment: .leading, spacing: 0) {
            filterBar(matches: matches)
            Divider()
            if let failure {
                HStack {
                    Image(systemName: "exclamationmark.circle")
                    Text(failure).lineLimit(2)
                    Button("Retry") { Task { await fetch(terms, page: nextPage) } }
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.top, 8)
            }
            if entries.isEmpty, !loading {
                ContentUnavailableView(query.isEmpty ? "No files here" : "No matching files",
                                       systemImage: "doc.on.doc",
                                       description: Text(query.isEmpty ? "Attachments from your conversations appear here." : "Try a different name, PDF phrase, or filter."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            ScrollView {
                if list {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            HStack(spacing: 10) {
                                Thumbnail(file: entry.file, store: store).frame(width: 60, height: 44)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: entry.file.name).fontWeight(.semibold).lineLimit(1)
                                    attribution(entry)
                                }
                                Spacer()
                                Text(fileSummary(entry)).font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(selection == entry.id ? Color.accentColor.opacity(0.12) : .clear)
                            .contentShape(Rectangle())
                            .modifier(LibraryInteraction(entry: entry, files: entries.map(\.file), store: store, selection: $selection, inspect: { inspector = true }))
                            Divider()
                        }
                    }.padding(12)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160, maximum: 300), spacing: 12)], alignment: .leading, spacing: 14) {
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 0) {
                                Thumbnail(file: entry.file, store: store).frame(maxWidth: .infinity).frame(height: 114)
                                Divider()
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: entry.file.name).font(.callout.bold()).lineLimit(1).truncationMode(.middle)
                                    attribution(entry)
                                }.padding(8)
                            }
                            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 11))
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                            .overlay {
                                RoundedRectangle(cornerRadius: 11).strokeBorder(selection == entry.id ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.separator),
                                                                              lineWidth: selection == entry.id ? 1.5 : 0.6)
                            }
                            .modifier(LibraryInteraction(entry: entry, files: entries.map(\.file), store: store, selection: $selection, inspect: { inspector = true }))
                        }
                    }.padding(16)
                }
                if loading { ProgressView().controlSize(.small).padding(8) }
                if more && !loading { Button("Load more files") { Task { await fetch(terms, page: nextPage) } }.padding(8) }
            }
        }
        .navigationTitle("Files")
        .navigationSubtitle(channelID.flatMap { channelName($0) } ?? "\(matches.count) attachments")
        .searchable(text: $query, prompt: "Search names and text in PDFs")
        .toolbar {
            Picker("Layout", selection: $list) {
                Label("Gallery", systemImage: "square.grid.2x2").tag(false)
                Label("List", systemImage: "list.bullet").tag(true)
            }.pickerStyle(.segmented)
            Button { inspector.toggle() } label: { Label("File details", systemImage: "sidebar.trailing") }
                .disabled(selection == nil)
        }
        .task(id: terms) {
            remoteIDs = []; nextPage = 0; more = false; failure = nil
            do { try await Task.sleep(for: .milliseconds(query.isEmpty ? 0 : 220)) } catch { return }
            await fetch(terms, page: 0)
        }
        .task(id: entriesToClassify) {
            // Only small, not-yet-classified PDFs are fetched when a page of results arrives.
            for id in entriesToClassify {
                guard !Task.isCancelled, let record = store.records[id] else { return }
                await store.prepare(record.file)
            }
        }
    }

    private var entriesToClassify: [String] {
        guard kind == .plots || kind == .documents else { return [] }
        return matches.filter { $0.file.isPDF && $0.file.size <= AttachmentStore.automaticDownloadLimit
            && store.info(for: $0.file) == nil && store.failures[$0.id] == nil }.map(\.id)
    }

    private func fetch(_ submitted: String, page: Int) async {
        loading = true
        defer { if submitted == terms { loading = false } }
        do {
            let result = try await store.search(submitted, page: page)
            guard submitted == terms, !Task.isCancelled else { return }
            remoteIDs.formUnion(result.map(\.id)); nextPage = page + 1; more = result.count == 60; failure = nil
        } catch {
            guard !Task.isCancelled, submitted == terms else { return }
            failure = "Server search is unavailable. Showing locally indexed files."
        }
    }

    private func filterBar(matches: [AttachmentRecord]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(Kind.allCases) { option in
                        Button {
                            kind = option
                        } label: {
                            Text("\(option.rawValue)  \(matches.filter { includes($0, kind: option) }.count)")
                                .font(.caption.weight(.medium)).fixedSize()
                        }.buttonStyle(.bordered).buttonBorderShape(.capsule).tint(kind == option ? .accentColor : .secondary)
                    }
                }
            }.scrollIndicators(.hidden)
            HStack {
                Menu {
                    Button("Anyone") { sender = "" }
                    ForEach(Array(Set(matchesForSenderMenu.map(\.userID))).filter { !$0.isEmpty }.sorted(), id: \.self) { id in
                        Button(users[id]?.displayName ?? String(id.prefix(8))) { sender = id }
                    }
                } label: { Text("From: " + (users[sender]?.displayName ?? "Anyone")) }
                if channelID == nil {
                    Menu {
                        Button("All conversations") { conversation = "" }
                        ForEach(channels) { channel in Button(channel.displayName) { conversation = channel.id } }
                    } label: { Text("In: " + (channelName(conversation) ?? "All conversations")) }
                }
                Picker("Date", selection: $period) { ForEach(Period.allCases) { Text($0.rawValue).tag($0) } }
                    .labelsHidden()
                Spacer()
            }.fixedSize(horizontal: false, vertical: true).controlSize(.small)
        }.padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var matchesForSenderMenu: [AttachmentRecord] { Array(store.records.values) }
    private func channelName(_ id: String) -> String? { channels.first { $0.id == id }?.displayName }
    private func attribution(_ entry: AttachmentRecord) -> some View {
        Text([users[entry.userID]?.displayName, channelName(entry.channelID)].compactMap { $0 }.joined(separator: " · "))
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
    }
    private func fileSummary(_ entry: AttachmentRecord) -> String {
        let size = ByteCountFormatter.string(fromByteCount: entry.file.size, countStyle: .file)
        if let pages = store.info(for: entry.file)?.pageCount { return "\(pages) \(pages == 1 ? "page" : "pages") · \(size)" }
        return "\(entry.file.fileExtension.uppercased()) · \(size)"
    }

    private func detail(_ entry: AttachmentRecord, files: [MMFile]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Thumbnail(file: entry.file, store: store).frame(maxWidth: .infinity).frame(height: 165)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                Text(verbatim: entry.file.name).font(.headline).textSelection(.enabled)
                Text(fileSummary(entry)).foregroundStyle(.secondary)
                Divider()
                LabeledContent("Posted by", value: users[entry.userID]?.displayName ?? String(entry.userID.prefix(8)))
                if let name = channelName(entry.channelID) { LabeledContent("In", value: name) }
                if entry.createdAt != .distantPast { Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary) }
                if !entry.message.isEmpty { MessageText(source: entry.message).lineLimit(5).textSelection(.enabled) }
                if !query.isEmpty, let pages = store.info(for: entry.file)?.textPages {
                    let found = pages.enumerated().filter { $0.element.localizedCaseInsensitiveContains(query) }.prefix(4)
                    ForEach(Array(found), id: \.offset) { index, page in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Page \(index + 1)").fontWeight(.semibold)
                            if let range = page.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
                                let lower = page.index(range.lowerBound, offsetBy: -35, limitedBy: page.startIndex) ?? page.startIndex
                                let upper = page.index(range.upperBound, offsetBy: 85, limitedBy: page.endIndex) ?? page.endIndex
                                Text(verbatim: String(page[lower..<upper])).font(.caption).lineLimit(3)
                            }
                        }
                    }
                }
                Divider()
                Button("Quick Look") { store.quickLook(entry.file, among: files, in: state) }.buttonStyle(.borderedProminent)
                Button("Jump to message") { jump(entry.channelID, entry.postID) }
                    .disabled(entry.channelID.isEmpty || entry.postID.isEmpty)
                if store.info(for: entry.file)?.isPlot == true {
                    Button("Copy as PNG") { store.copyPNG(entry.file) }
                    Button("Pin Plot") { store.pin(entry.file) }
                }
                Button(entry.file.isPDF ? "Open in Preview" : "Open in Default App") { store.open(entry.file) }
                Button("Save As…") { store.saveAs(entry.file) }
                if store.downloading.contains(entry.id) { Button("Cancel Download") { store.cancelDownload(entry.file) } }
                Button("Forward…") {
                    Task {
                        do { forward(try await store.url(for: entry.file)) }
                        catch { store.message = error.localizedDescription }
                    }
                }
            }.font(.callout).padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct LibraryInteraction: ViewModifier {
    let entry: AttachmentRecord
    let files: [MMFile]
    let store: AttachmentStore
    @Binding var selection: String?
    let inspect: () -> Void
    @FocusState private var keyboardFocus: Bool
    @Environment(\.attachmentWindow) private var state
    func body(content: Content) -> some View {
        content.contentShape(Rectangle())
            .contentShape(.focusEffect, .rect(cornerRadius: 11))
            .focusable().focused($keyboardFocus)
            .onChange(of: keyboardFocus) { if keyboardFocus { state?.select(entry.file, among: files) } }
            .onKeyPress(.escape) { deselect(); return .handled }
            .onTapGesture(count: 2) { store.open(entry.file) }
            .onTapGesture {
                if NSEvent.modifierFlags.contains(.option), store.info(for: entry.file)?.isPlot == true { store.pin(entry.file); return }
                if selection == entry.id { deselect(); return }
                keyboardFocus = true
                selection = entry.id
                state?.select(entry.file, among: files)
                inspect()
            }
            .onHover { inside in
                state?.hover(entry.file, among: files, inside: inside)
            }
            .onDrag { store.dragProvider(for: entry.file) }
            .contextMenu {
                Button("Quick Look") { store.quickLook(entry.file, among: files, in: state) }
                Button("Save As…") { store.saveAs(entry.file) }
                Button("Open in Default App") { store.open(entry.file) }
                if store.info(for: entry.file)?.isPlot == true { Button("Copy as PNG") { store.copyPNG(entry.file) } }
            }
            .accessibilityLabel(entry.file.name)
    }
    private func deselect() {
        selection = nil
        state?.deselect()
        keyboardFocus = false
    }
}

private struct Thumbnail: View {
    let file: MMFile
    let store: AttachmentStore
    var body: some View {
        ZStack {
            Rectangle().fill(.background.secondary)
            if let url = store.localFiles[file.id], let info = store.info(for: file), info.isPlot || (info.pageCount ?? 0) > 0 {
                AttachmentRaster(url: url, pdf: file.isPDF)
            } else {
                VStack(spacing: 4) {
                    Image(systemName: file.isPDF ? "doc.richtext" : file.isImage ? "photo" : "doc")
                        .font(.title).foregroundStyle(.secondary)
                    Text(file.fileExtension.uppercased()).font(.caption2.bold()).foregroundStyle(.secondary)
                }
            }
        }.task(id: file) { await store.prepare(file) }
    }
}
