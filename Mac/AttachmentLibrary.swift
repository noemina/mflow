import MFlowCore
import SwiftUI

struct AttachmentLibrary: View {
    let store: AttachmentStore
    let channels: [MMChannel]
    let users: [String: MMUser]
    let resolveUsers: (Set<String>) async -> Void
    var channelID: String? = nil
    var initialFileID: String? = nil
    var backToChannel: (() -> Void)? = nil
    let jump: (String, String) -> Void
    let forward: (AttachmentOriginalLease) -> Void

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
    @State private var kind = LibraryKind.all
    @State private var period = Period.all
    @State private var sender = ""
    @State private var conversation = ""
    @State private var list = false
    @State private var selection: String?
    @State private var showingInfo = false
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
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    @State private var page = LibraryPage()
    @State private var localFailure: String?
    @State private var reading = true
    @State private var requestedCount = 100
    @State private var loaded: Request?
    @State private var selectedPages: [String] = []
    @State private var selectedRecord: AttachmentRecord?
    @State private var since: Date?

    private struct Selection: Equatable { let id: String?; let revision: Int }

    private struct Request: Hashable {
        let filter: LibraryFilter
        let revision: Int
        let count: Int
    }

    private var request: Request {
        Request(filter: LibraryFilter(text: query, channel: channelID ?? conversation, sender: sender,
                                      since: since, kind: kind, remote: remoteIDs),
                revision: store.libraryRevision, count: requestedCount)
    }

    private func load(_ submitted: Request) async {
        reading = true
        defer { if !Task.isCancelled { reading = false } }
        do {
            try await Task.sleep(for: .milliseconds(query.isEmpty ? 20 : 90))
            let append = loaded?.filter == submitted.filter && loaded?.revision == submitted.revision
            let start = append ? page.entries.count : 0
            guard start < submitted.count else { return }
            let result = try await store.libraryPage(submitted.filter, limit: submitted.count - start, offset: start)
            try Task.checkCancellation()
            guard request == submitted else { return }
            if start == 0 { page = result }
            else { page.entries.append(contentsOf: result.entries) }
            loaded = submitted
            localFailure = nil
        } catch {
            if !Task.isCancelled { localFailure = error.localizedDescription }
        }
    }

    private func isPicture(_ file: MMFile) -> Bool { file.isImage || store.info(for: file)?.isPlot == true }

    var body: some View {
        gallery.frame(minWidth: 300)
            .onChange(of: initialFileID, initial: true) {
                if let id = initialFileID { selection = id; showingInfo = true }
            }
            .onChange(of: selection) {
                if selection == nil { showingInfo = false }
            }
    }

    private var infoPopover: some View {
        ZStack {
            if let entry = selectedRecord, entry.id == selection {
                detail(entry)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 320, height: 400)
        .task(id: Selection(id: selection, revision: store.libraryRevision)) {
            guard let selection else { return }
            let record = try? await store.libraryRecord(selection)
            guard !Task.isCancelled else { return }
            guard let record else {
                self.selection = nil
                return
            }
            selectedRecord = record
            guard !query.isEmpty else { return }
            let pages = try? await store.indexedPages(selection)
            if !Task.isCancelled { selectedPages = pages ?? [] }
        }
        .onDisappear { selectedRecord = nil; selectedPages = [] }
    }

    private func interaction(_ entry: AttachmentRecord, files: [MMFile]) -> LibraryInteraction {
        LibraryInteraction(entry: entry, files: files, store: store, selection: $selection,
                           showInfo: { showingInfo = true }, jump: jump, forward: forward)
    }

    private var gallery: some View {
        let entries = page.entries
        let files = entries.map(\.file)
        return ScrollView {
            if let localFailure { Text(localFailure).foregroundStyle(.secondary) }
            if let failure {
                HStack {
                    Image(systemName: "exclamationmark.circle")
                    Text(failure).lineLimit(2)
                    Button("Retry") { Task { await fetch(terms, page: nextPage) } }
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.top, 8)
            }
            if list {
                LazyVStack(spacing: 0) {
                    ForEach(entries) { entry in
                        HStack(spacing: 10) {
                            if isPicture(entry.file) {
                                thumbnail(entry).aspectRatio(store.info(for: entry.file)?.aspect ?? 4.0 / 3.0, contentMode: .fit)
                                    .frame(maxWidth: 200, maxHeight: 100, alignment: .leading)
                                Spacer()
                            } else {
                                thumbnail(entry).frame(width: 60, height: 44)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: entry.file.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                                    attribution(entry)
                                }
                                Spacer()
                                Text(fileSummary(entry)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(selection == entry.id ? Color.accentColor.opacity(0.12) : .clear)
                        .contentShape(Rectangle())
                        .onAppear { loadMoreIfNeeded(entry) }
                        .modifier(interaction(entry, files: files))
                        Divider()
                    }
                }.padding(12)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160, maximum: 300), spacing: 12)], alignment: .leading, spacing: 14) {
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 0) {
                            if isPicture(entry.file) {
                                thumbnail(entry)
                                    .aspectRatio(store.info(for: entry.file)?.aspect ?? 4.0 / 3.0, contentMode: .fit)
                                    .frame(maxWidth: .infinity, maxHeight: 300)
                            } else {
                                thumbnail(entry).frame(maxWidth: .infinity).frame(height: 114)
                                Divider()
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: entry.file.name).font(.callout.bold()).lineLimit(1).truncationMode(.middle)
                                    Text(fileSummary(entry)).font(.caption).foregroundStyle(.secondary)
                                    attribution(entry)
                                }.padding(8)
                            }
                        }
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 11))
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                        .overlay {
                            RoundedRectangle(cornerRadius: 11).strokeBorder(selection == entry.id ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.separator),
                                                                          lineWidth: selection == entry.id ? 1.5 : 0.6)
                        }
                        .onAppear { loadMoreIfNeeded(entry) }
                        .modifier(interaction(entry, files: files))
                    }
                }.padding(16)
            }
            if reading || loading { ProgressView().controlSize(.small).padding(8) }
            if more && !loading { Button("Load more files") { Task { await fetch(terms, page: nextPage) } }.padding(8) }
        }
        .overlay {
            if entries.isEmpty, !loading, !reading, localFailure == nil, failure == nil {
                ContentUnavailableView(query.isEmpty ? "No files here" : "No matching files",
                                       systemImage: "doc.on.doc",
                                       description: Text(query.isEmpty ? "Attachments from your conversations appear here." : "Try a different name, PDF phrase, or filter."))
                    .allowsHitTesting(false)
            }
        }
        .safeAreaBar(edge: .top, spacing: 0) { filterBar }
        .safeAreaInset(edge: .bottom, alignment: .center, spacing: 0) {
            if let scanned = store.scannedFiles {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking files… \(scanned) scanned").monospacedDigit()
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
                .padding(.vertical, 10)
                .allowsHitTesting(false)
            }
        }
        .navigationTitle("Files")
        .navigationSubtitle(channelID.flatMap { channelName($0) } ?? "\(page.counts[.all, default: 0]) indexed attachments")
        .searchable(text: $query, prompt: "Search filenames, captions and PDFs")
        .toolbar {
            Picker("Layout", selection: $list) {
                Label("Gallery", systemImage: "square.grid.2x2").tag(false)
                Label("List", systemImage: "list.bullet").tag(true)
            }.pickerStyle(.segmented)
            Button { showingInfo.toggle() } label: { Label("Get Info", systemImage: "info.circle") }
                .help("Get Info")
                .keyboardShortcut("i", modifiers: .command)
                .disabled(selection == nil)
                .popover(isPresented: $showingInfo, arrowEdge: .bottom) { infoPopover }
        }
        .onChange(of: period) { since = period.since }
        .onChange(of: request.filter) { requestedCount = 100 }
        .task(id: request) { await load(request) }
        .task(id: terms) {
            remoteIDs = []; nextPage = 0; more = false; failure = nil
            loading = false
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
            await fetch(terms, page: 0)
        }
    }

    private func fetch(_ submitted: String, page: Int) async {
        loading = true
        defer { if submitted == terms { loading = false } }
        do {
            let result = try await store.search(submitted, page: page)
            guard submitted == terms, !Task.isCancelled else { return }
            remoteIDs.formUnion(result.map(\.id)); nextPage = page + 1; more = result.count == MattermostClient.fileSearchPageSize; failure = nil
        } catch {
            guard !Task.isCancelled, submitted == terms else { return }
            failure = "Server search is unavailable. Showing locally indexed files."
        }
    }

    private func loadMoreIfNeeded(_ entry: AttachmentRecord) {
        if entry.id == page.entries.last?.id, page.entries.count < page.counts[kind, default: 0] {
            requestedCount = page.entries.count + 100
        }
    }

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = store.syncFailure {
                HStack {
                    Text(error).lineLimit(2)
                    Button("Retry") { store.syncLibrary(force: true) }
                }.font(.caption)
            }
            if let channelID, let backToChannel {
                Button(action: backToChannel) {
                    Label("Back to \(channelName(channelID) ?? String(localized: "conversation"))", systemImage: "chevron.backward")
                }
                .buttonStyle(.borderless)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(LibraryKind.allCases) { option in
                        WorkspaceFilterPill(title: option.rawValue, count: page.counts[option, default: 0],
                                            selected: kind == option) { kind = option }
                    }
                }
            }.scrollIndicators(.hidden)
            HStack {
                SearchPicker(label: "From", prompt: "Find a sender",
                             value: sender.isEmpty ? "Anyone" : users[sender]?.displayName ?? String(sender.prefix(8)),
                             selection: sender, prepare: { await resolveUsers(Set(page.senders)) }, choices: {
                    let senders = page.senders.map { id in
                        let user = users[id]
                        return PickerChoice(id: id, title: user?.displayName ?? String(id.prefix(8)),
                                            detail: user.map { "@" + $0.username } ?? "",
                                            aliases: user?.nickname ?? "", symbol: "person")
                    }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                    return [PickerChoice(id: "", title: "Anyone", symbol: "person.2")] + senders
                }) { sender = $0 }
                if channelID == nil {
                    SearchPicker(label: "In", prompt: "Find a conversation", value: channelName(conversation) ?? "All conversations",
                                 selection: conversation, choices: {
                        [PickerChoice(id: "", title: "All conversations", symbol: "bubble.left.and.bubble.right")]
                            + channels.map(\.pickerChoice)
                    }) { conversation = $0 }
                }
                Picker("Date", selection: $period) { ForEach(Period.allCases) { Text($0.rawValue).tag($0) } }
                    .labelsHidden()
                Spacer()
            }.fixedSize(horizontal: false, vertical: true).controlSize(.small)
        }.padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func channelName(_ id: String) -> String? { channels.first { $0.id == id }?.workspaceTitle }
    private func attribution(_ entry: AttachmentRecord) -> some View {
        HStack(spacing: 4) {
            if let user = users[entry.userID] {
                Text(verbatim: user.displayName).authorLink(user.id)
                if channelName(entry.channelID) != nil { Text("·") }
            }
            if let channel = channelName(entry.channelID) { Text(verbatim: channel) }
        }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
    }
    private func thumbnail(_ entry: AttachmentRecord) -> some View {
        AttachmentThumbnail(file: entry.file, store: store, allowOriginal: false)
    }

    private func fileSummary(_ entry: AttachmentRecord) -> String {
        entry.file.displaySummary(info: store.info(for: entry.file))
    }

    private func detail(_ entry: AttachmentRecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                thumbnail(entry).frame(maxWidth: .infinity).frame(height: 165)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                Text(verbatim: entry.file.name).font(.headline).textSelection(.enabled)
                Text(fileSummary(entry)).foregroundStyle(.secondary)
                Divider()
                LabeledContent("Posted by", value: users[entry.userID]?.displayName ?? String(entry.userID.prefix(8)))
                if let name = channelName(entry.channelID) { LabeledContent("In", value: name) }
                if entry.createdAt != .distantPast { Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary) }
                if !entry.message.isEmpty { MessageText(source: entry.message).lineLimit(5).textSelection(.enabled) }
                if !query.isEmpty, !selectedPages.isEmpty {
                    let found = selectedPages.enumerated().filter { $0.element.localizedCaseInsensitiveContains(query) }.prefix(4)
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
            }.font(.callout).padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct LibraryInteraction: ViewModifier {
    let entry: AttachmentRecord
    let files: [MMFile]
    let store: AttachmentStore
    @Binding var selection: String?
    let showInfo: () -> Void
    let jump: (String, String) -> Void
    let forward: (AttachmentOriginalLease) -> Void
    @FocusState private var keyboardFocus: Bool
    @Environment(\.attachmentWindow) private var state
    func body(content: Content) -> some View {
        content.attachmentPreviewSource(entry.file).contentShape(Rectangle())
            .contentShape(.focusEffect, .rect(cornerRadius: 11))
            .focusable().focused($keyboardFocus)
            .onChange(of: keyboardFocus) { if keyboardFocus { select() } }
            .onKeyPress(.escape) { deselect(); return .handled }
            .onTapGesture(count: 2) { store.open(entry.file) }
            .onTapGesture {
                if NSEvent.modifierFlags.contains(.option), entry.file.isImage || store.info(for: entry.file)?.isPlot == true { store.pin(entry.file); return }
                if state?.selectionAtMouseDown == entry.id { deselect(); return }
                keyboardFocus = true
                select()
            }
            .onHover { inside in
                state?.hover(entry.file, among: files, inside: inside)
            }
            .onDrag { store.dragProvider(for: entry.file) }
            .contextMenu { fileActions }
            .accessibilityLabel(entry.file.name)
            .accessibilityAction(named: "Get Info") { select(); showInfo() }
    }

    @ViewBuilder private var fileActions: some View {
        Button("Quick Look") { store.quickLook(entry.file, among: files, in: state) }
        Button("Open in Default App") { store.open(entry.file) }
        Button("Save As…") { store.saveAs(entry.file) }
        if store.downloading.contains(entry.id) {
            Button("Cancel Download") { store.cancelDownload(entry.file) }
        }
        Divider()
        Button("Get Info") { select(); showInfo() }
        Button("Jump to Message") {
            Task {
                do {
                    if case let .message(channel, post) = try await store.originalMessage(for: entry.file) {
                        jump(channel, post)
                    }
                } catch { store.message = error.localizedDescription }
            }
        }.disabled(entry.postID.isEmpty && (entry.file.postID ?? "").isEmpty)
        Button("Forward…") {
            Task {
                do { forward(try await store.acquireOriginal(entry.file)) }
                catch { store.message = error.localizedDescription }
            }
        }
        if entry.file.isImage || store.info(for: entry.file)?.isPlot == true {
            Divider()
            Button("Copy as PNG") { store.copyPNG(entry.file) }
            Button("Pin Image") { store.pin(entry.file) }
        }
    }

    private func select() {
        selection = entry.id
        state?.select(entry.file, among: files)
    }

    private func deselect() {
        selection = nil
        state?.deselect()
        keyboardFocus = false
    }
}
