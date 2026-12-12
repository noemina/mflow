import AppKit
import MFlowCore
import SwiftUI
import UniformTypeIdentifiers

/// Render at the view's actual backing resolution, including after resizing or moving displays.
struct AttachmentRaster: View {
    let url: URL
    let pdf: Bool
    var page = 0
    var fit = true
    @Environment(\.displayScale) private var scale
    @State private var image: CGImage?

    var body: some View {
        GeometryReader { geometry in
            let width = Int(ceil(max(1, geometry.size.width) * scale))
            ZStack {
                if pdf { Color.white }
                if let image {
                    Image(decorative: image, scale: scale)
                        .resizable().interpolation(.high).aspectRatio(contentMode: fit ? .fit : .fill)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .task(id: "\(url.path)|\(page)|\(width)") {
                let render = await AttachmentRenderer.shared.image(url, pdf: pdf, page: page, pixelWidth: width)
                if !Task.isCancelled { image = render }
            }
        }
    }
}

struct PostAttachments: View {
    let post: MMPost
    let context: [MMPost]
    let store: AttachmentStore

    var body: some View {
        let files = store.files(for: post)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(groups(files), id: \.first?.id) { group in
                if group.count > 1 {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 8) {
                            ForEach(group) { file in card(file).frame(minWidth: 150, maxWidth: 500) }
                        }
                        VStack(alignment: .leading, spacing: 8) { ForEach(group) { card($0) } }
                    }
                } else if let file = group.first {
                    card(file)
                }
            }
            if files.count < post.fileIDs.count {
                HStack {
                    if let id = post.fileIDs.first(where: { store.failures[$0] != nil }) {
                        Image(systemName: "paperclip")
                        Text(store.failures[id] ?? "Could not load attachment")
                        Button("Retry") { Task { await store.resolveMetadata(for: post) } }
                    } else { ProgressView().controlSize(.small); Text("Loading attachments…") }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: post) { await store.resolveMetadata(for: post) }
    }

    private func card(_ file: MMFile) -> some View {
        AttachmentCard(file: file, context: { context.flatMap { store.files(for: $0) } }, store: store)
    }

    private func groups(_ files: [MMFile]) -> [[MMFile]] {
        var groups: [[MMFile]] = []
        for file in files {
            if store.info(for: file)?.isPlot == true, let last = groups.last, last.count == 1,
               let previous = last.first, store.info(for: previous)?.isPlot == true {
                groups[groups.count - 1].append(file)
            } else { groups.append([file]) }
        }
        return groups
    }
}

struct AttachmentCard: View {
    let file: MMFile
    let context: () -> [MMFile]
    let store: AttachmentStore
    var compact = false
    var emphasizeSelection = true
    @FocusState private var keyboardFocus: Bool
    @Environment(\.attachmentWindow) private var state
    @Environment(\.attachmentSpaceOwner) private var spaceOwner

    private var info: AttachmentInfo? { store.info(for: file) }
    private var local: URL? { store.localFiles[file.id] }
    private var plot: Bool { info?.isPlot == true && local != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if plot, let local, let info {
                AttachmentRaster(url: local, pdf: file.isPDF)
                    .aspectRatio(max(0.65, min(3.4, info.aspect)), contentMode: .fit)
                Divider()
                HStack(spacing: 6) {
                    Text(verbatim: file.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 1)
                    Text([file.isPDF ? "PDF · 1 page" : file.fileExtension.uppercased(),
                          ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)].joined(separator: " · "))
                        .lineLimit(1).foregroundStyle(.secondary)
                }
                .font(.caption).padding(.horizontal, 9).padding(.vertical, 7)
            } else if file.isPDF && file.size <= AttachmentStore.automaticDownloadLimit && info == nil && store.failures[file.id] == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: file.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if store.downloading.contains(file.id) { Button("Cancel") { store.cancelDownload(file) }.buttonStyle(.link) }
                }.font(.callout).padding(10)
            } else {
                HStack(spacing: 8) {
                    FileKindTag(file: file)
                    Text(verbatim: file.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 1)
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                    if store.downloading.contains(file.id) {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { store.cancelDownload(file) }.buttonStyle(.link)
                    }
                    else if local == nil {
                        Button(store.failures[file.id] == nil ? "Download" : "Retry") {
                            Task { do { _ = try await store.url(for: file) } catch { store.message = error.localizedDescription } }
                        }.buttonStyle(.link)
                    }
                }
                .font(.callout).padding(10)
                if let local, file.isPDF, let count = info?.pageCount, count > 1 {
                    Divider()
                    HStack(spacing: 6) {
                        ForEach(0..<min(count, 4), id: \.self) { index in
                            AttachmentRaster(url: local, pdf: true, page: index)
                                .aspectRatio(1.55, contentMode: .fit)
                                .overlay(alignment: .bottomLeading) {
                                    Text("\(index + 1)").font(.caption2).foregroundStyle(.black)
                                        .padding(.horizontal, 3).background(.white.opacity(0.88)).padding(3)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        }
                        if count > 4 { Text("+\(count - 4)").font(.caption).foregroundStyle(.secondary) }
                    }.padding(8)
                    Divider()
                    Button { store.quickLook(file, among: context(), in: state) } label: {
                        Label("Quick Look", systemImage: "eye").font(.caption)
                    }.buttonStyle(.link).padding(.horizontal, 10).padding(.vertical, 6)
                }
            }
        }
        .frame(maxWidth: compact ? .infinity : 500, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 11))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11).strokeBorder(
                emphasizeSelection && state?.selectedID == file.id ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.separator),
                lineWidth: emphasizeSelection && state?.selectedID == file.id ? 1.6 : 0.7)
        }
        .attachmentPreviewSource(file)
        .contentShape(.rect(cornerRadius: 11))
        .focusable().focusEffectDisabled().focused($keyboardFocus)
        .onChange(of: keyboardFocus) { if keyboardFocus { state?.select(file, among: context(), owner: spaceOwner) } }
        .onChange(of: state?.selectedID) { if state?.selectedID != file.id { keyboardFocus = false } }
        .onKeyPress(.space, phases: .down) { press in
            guard press.modifiers.isEmpty, keyboardFocus else { return .ignored }
            store.quickLook(file, among: context(), in: state)
            return .handled
        }
        .onKeyPress(.escape) {
            guard state?.selectedID == file.id else { return .ignored }
            state?.deselect()
            keyboardFocus = false
            return .handled
        }
        .onTapGesture(count: 2) { store.open(file) }
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.option), plot { store.pin(file); return }
            if state?.selectionAtMouseDown == file.id {
                state?.deselect()
                keyboardFocus = false
            } else {
                keyboardFocus = true
                state?.select(file, among: context(), owner: spaceOwner)
            }
        }
        .onTranscriptHover { hovering in
            state?.hover(file, among: hovering ? context() : [], inside: hovering)
        }
        .contextMenu {
            Button("Save As…") { store.saveAs(file) }
            Button("Quick Look") { store.quickLook(file, among: context(), in: state) }
            Button("Open in Default App") { store.open(file) }
            if plot {
                Button("Copy as PNG") { store.copyPNG(file) }
                Button("Pin Plot") { store.pin(file) }
            }
            if let local { Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([local]) } }
        }
        .onDrag { store.dragProvider(for: file) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(file.name)
        .accessibilityAction(named: "Quick Look") { store.quickLook(file, among: context(), in: state) }
        .help("Space to Quick Look · Double-click to open")
        .task(id: file) { await store.prepare(file) }
    }

    private var summary: String {
        let size = ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
        if let count = info?.pageCount { return "\(count) pages · \(size)" }
        if info?.isLocked == true { return "Locked · \(size)" }
        return size
    }
}

private struct FileKindTag: View {
    let file: MMFile
    var body: some View {
        Text(file.fileExtension.isEmpty ? "FILE" : String(file.fileExtension.uppercased().prefix(8)))
            .font(.caption2.bold()).foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 2)
            .background(file.isPDF ? Color.red : Color.secondary, in: RoundedRectangle(cornerRadius: 4))
    }
}

extension AttachmentStore {
    func dragProvider(for file: MMFile) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = file.name
        let type = UTType(filenameExtension: file.fileExtension) ?? .data
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [.openInPlace], visibility: .all) { @Sendable done in
            let completion = FileDragCompletion(done)
            Task { @MainActor in
                do { completion.call(try await self.url(for: file), nil) } catch { completion.call(nil, error) }
            }
            return nil
        }
        if info(for: file)?.isPlot == true, type != .png {
            provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { @Sendable done in
                let completion = PNGDragCompletion(done)
                Task { @MainActor in
                    do {
                        let fileURL = try await self.url(for: file)
                        guard let bytes = await AttachmentRenderer.shared.png(fileURL, pdf: file.isPDF) else { throw CocoaError(.fileReadCorruptFile) }
                        completion.call(bytes, nil)
                    } catch { completion.call(nil, error) }
                }
                return nil
            }
        }
        // Finder and file-URL aware destinations can take the original directly.
        if let url = localFiles[file.id] {
            provider.registerObject(url as NSURL, visibility: .all)
        }
        return provider
    }
}

// NSItemProvider supplies these unannotated escaping completion blocks on its
// own queue. Each is called exactly once after the async transfer completes.
private struct FileDragCompletion: @unchecked Sendable {
    let block: (URL?, Bool, Error?) -> Void
    init(_ block: @escaping (URL?, Bool, Error?) -> Void) { self.block = block }
    func call(_ url: URL?, _ error: Error?) { block(url, true, error) }
}
private struct PNGDragCompletion: @unchecked Sendable {
    let block: (Data?, Error?) -> Void
    init(_ block: @escaping (Data?, Error?) -> Void) { self.block = block }
    func call(_ data: Data?, _ error: Error?) { block(data, error) }
}

struct StagedAttachmentStrip: View {
    let store: AttachmentStore
    let key: String
    var body: some View {
        let items = store.staged(for: key)
        if !items.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    ForEach(items) { item in
                        HStack(spacing: 7) {
                            if item.pageCount != nil || UTType(filenameExtension: item.url.pathExtension)?.conforms(to: .image) == true {
                                AttachmentRaster(url: item.url, pdf: item.pageCount != nil)
                                    .frame(width: 42, height: 32).clipShape(RoundedRectangle(cornerRadius: 4))
                            } else { Image(systemName: "doc").foregroundStyle(.secondary) }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.name).font(.caption.bold()).lineLimit(1)
                                Text(item.pageCount == 1 ? "1 page · inline plot" : item.pageCount.map { "\($0) pages · document" } ?? ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                    .foregroundStyle(.secondary).font(.caption2)
                            }
                            Button { store.removeStaged([item], for: key) } label: { Image(systemName: "xmark") }
                                .buttonStyle(.borderless).accessibilityLabel("Remove \(item.name)")
                        }
                        .padding(6).background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }
}
