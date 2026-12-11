import AppKit
import ImageIO
import MFlowCore
import SwiftUI

@MainActor @Observable
final class EmojiStore {
    private(set) var catalog: [String: String]?
    private var images: [String: CGImage] = [:]
    @ObservationIgnored private var client: MattermostClient?
    @ObservationIgnored private var catalogTask: Task<Void, Never>?
    @ObservationIgnored private var downloads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var retryCatalog = Date.distantPast
    @ObservationIgnored private var retryImage: [String: Date] = [:]

    func configure(client: MattermostClient?) {
        guard self.client !== client else { return }
        self.client = client
        reset()
    }

    func reset() {
        catalogTask?.cancel()
        catalogTask = nil
        for download in downloads.values { download.cancel() }
        downloads = [:]
        catalog = nil
        images = [:]
        retryCatalog = .distantPast
        retryImage = [:]
    }

    func loadCatalog() {
        guard catalog == nil, catalogTask == nil, Date.now >= retryCatalog, let client else { return }
        catalogTask = Task {
            do {
                let entries = try await client.customEmoji()
                try Task.checkCancellation()
                catalog = Dictionary(entries.map { ($0.name, $0.id) }, uniquingKeysWith: { _, latest in latest })
            } catch {
                guard !Task.isCancelled else { return }
                retryCatalog = .now.addingTimeInterval(10)
            }
            catalogTask = nil
        }
    }

    func image(named name: String) -> CGImage? {
        guard let catalog else { loadCatalog(); return nil }
        guard let id = catalog[name] else { return nil }
        if let image = images[id] { return image }
        guard let client, downloads[id] == nil, (retryImage[id] ?? .distantPast) <= .now else { return nil }
        downloads[id] = Task {
            do {
                let data = try await client.emojiImage(id: id)
                try Task.checkCancellation()
                let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                               kCGImageSourceCreateThumbnailWithTransform: true,
                               kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { throw CocoaError(.fileReadCorruptFile) }
                images[id] = image
            } catch {
                guard !Task.isCancelled else { return }
                retryImage[id] = .now.addingTimeInterval(10)
            }
            downloads[id] = nil
        }
        return nil
    }

    func glyph(named name: String, size: CGFloat) -> Text? {
        guard let image = image(named: name) else { return nil }
        let scale = CGFloat(max(image.width, image.height)) / size
        return Text(Image(decorative: image, scale: scale).renderingMode(.original))
            .baselineOffset(-size * 0.12).accessibilityLabel(":\(name):")
    }
}

struct EmojiChooser: View {
    let select: (String) -> Void
    @Environment(EmojiStore.self) private var emoji: EmojiStore?
    @State private var query = ""
    static let common = [("thumbsup", "👍"), ("heart", "❤️"), ("eyes", "👀"), ("tada", "🎉"), ("rocket", "🚀"),
                         ("white_check_mark", "✅"), ("thinking", "🤔"), ("wave", "👋"), ("laughing", "😆"), ("clap", "👏"),
                         ("fire", "🔥"), ("pray", "🙏"), ("star", "⭐"), ("smile", "😄"), ("thumbsdown", "👎")]
    static func unicode(for name: String) -> String? {
        if name == "+1" { return "👍" }
        if name == "-1" { return "👎" }
        return common.first { $0.0 == name }?.1
    }
    static func symbol(for name: String) -> String { unicode(for: name) ?? ":\(name):" }

    private var term: String { query.trimmingCharacters(in: CharacterSet(charactersIn: ": ")) }

    var body: some View {
        let custom = emoji?.catalog?.keys.filter { Self.unicode(for: $0) == nil }.sorted() ?? []
        let names = Self.common.map(\.0) + custom
        let matches = names.filter { term.isEmpty || $0.localizedCaseInsensitiveContains(term) }
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search emoji", text: $query).onSubmit { if !term.isEmpty { select(term) } }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 6) {
                    ForEach(matches, id: \.self) { name in
                        Button { select(name) } label: {
                            Group {
                                if let symbol = Self.unicode(for: name) { Text(verbatim: symbol).font(.title2) }
                                else if let image = emoji?.image(named: name) {
                                    Image(decorative: image, scale: 1).resizable().scaledToFit().frame(width: 22, height: 22)
                                } else { Image(systemName: "face.dashed").foregroundStyle(.secondary) }
                            }.frame(width: 29, height: 29).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(name).help(":\(name):")
                    }
                }
            }.frame(height: min(186, CGFloat(max(1, (matches.count + 5) / 6)) * 35))
        }.padding(12).frame(width: 248)
            .onAppear { emoji?.loadCatalog() }
    }
}
