import AppKit
import ImageIO
import MFlowCore
import SwiftUI
import UniformTypeIdentifiers

/// Shared decoded thumbnails; Core Animation schedules the frames without updating SwiftUI.
final class EmojiArtwork: Sendable {
    let frames: [CGImage]
    let keyTimes: [Double]
    let duration: Double
    let plays: Float
    var poster: CGImage { frames[0] }
    var isAnimated: Bool { frames.count > 1 }
    var byteCount: Int { frames.reduce(0) { $0 + $1.bytesPerRow * $1.height } }

    init(frames: [CGImage], starts: [Double], duration: Double, plays: Float) {
        self.frames = frames
        self.duration = duration
        self.keyTimes = starts.map { $0 / duration }
        self.plays = plays
    }

    @MainActor func glyph(name: String, size: CGFloat, placeholder: Bool = false) -> Text {
        let scale = CGFloat(max(poster.width, poster.height)) / size
        let image = Image(decorative: poster, scale: scale)
        let glyph = placeholder ? Text(image.renderingMode(.template)).foregroundColor(.clear) : Text(image.renderingMode(.original))
        return glyph.baselineOffset(-size * 0.12).accessibilityLabel(":\(name):")
    }
}

/// Serialize ImageIO work when a grid of emoji comes into view.
private actor EmojiDecoder {
    static let shared = EmojiDecoder()

    func decode(_ data: Data) throws -> EmojiArtwork {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let count = CGImageSourceGetCount(source)
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceShouldCacheImmediately: true,
                       kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary
        let format: (properties: CFString, delay: CFString, clamped: CFString, loop: CFString)?
        let type = CGImageSourceGetType(source) as String?
        switch type {
        case UTType.gif.identifier:
            format = (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFLoopCount)
        case UTType.png.identifier:
            format = (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGLoopCount)
        case UTType.webP.identifier:
            format = (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime, kCGImagePropertyWebPLoopCount)
        default: format = nil
        }
        let frameCount = format == nil ? 1 : count
        // Preserve the full duration of long animations while bounding decoded pixel memory.
        let maxFrames = 180
        let stride = (frameCount + maxFrames - 1) / maxFrames
        var frames: [CGImage] = []
        var starts: [Double] = []
        var duration = 0.0
        for index in 0..<frameCount {
            try Task.checkCancellation()
            if index.isMultiple(of: stride) {
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options) else { throw CocoaError(.fileReadCorruptFile) }
                frames.append(image)
                starts.append(duration)
            }
            var delay = 0.1
            if let format, frameCount > 1,
               let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
               let frame = properties[format.properties] as? [CFString: Any],
               let seconds = (frame[format.delay] ?? frame[format.clamped]) as? Double, seconds.isFinite, seconds > 0 {
                delay = seconds
            }
            duration += delay
        }
        var plays: Float = 1
        if frameCount > 1, let format, let metadata = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
           let properties = metadata[format.properties] as? [CFString: Any], let loops = properties[format.loop] as? Int {
            plays = loops == 0 ? .infinity : Float(loops) + (type == UTType.gif.identifier ? 1 : 0)
        }
        return EmojiArtwork(frames: frames, starts: starts, duration: duration, plays: plays)
    }
}

@MainActor @Observable
final class EmojiStore {
    /// Only the views using this emoji depend on its download completing.
    @Observable fileprivate final class Entry {
        weak var artwork: EmojiArtwork?
        @ObservationIgnored var task: Task<Void, Never>?
        @ObservationIgnored var retryAfter = Date.distantPast
    }

    private(set) var catalog: [String: String]?
    private struct CachedArtwork {
        let artwork: EmojiArtwork
        var lastUse: UInt64
    }

    @ObservationIgnored private var cache: [String: CachedArtwork] = [:]
    @ObservationIgnored private var lastUse: UInt64 = 0
    @ObservationIgnored private var cachedBytes = 0
    private let cacheByteLimit: Int
    @ObservationIgnored private var entries: [String: Entry] = [:]
    @ObservationIgnored private var client: MattermostClient?
    @ObservationIgnored private var catalogTask: Task<Void, Never>?
    @ObservationIgnored private var retryCatalog = Date.distantPast

    init(cacheByteLimit: Int = 32 * 1024 * 1024) { self.cacheByteLimit = cacheByteLimit }

    func configure(client: MattermostClient?) {
        guard self.client !== client else { return }
        self.client = client
        reset()
    }

    func reset() {
        catalogTask?.cancel()
        catalogTask = nil
        for entry in entries.values { entry.task?.cancel() }
        entries = [:]
        cache.removeAll()
        cachedBytes = 0
        catalog = nil
        retryCatalog = .distantPast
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

    func artwork(named name: String) -> EmojiArtwork? {
        guard let catalog else { loadCatalog(); return nil }
        guard let id = catalog[name] else { return nil }
        let entry = entries[id] ?? Entry()
        if let artwork = entry.artwork {
            lastUse &+= 1
            cache[id]?.lastUse = lastUse
            return artwork
        }
        guard let client, entry.task == nil, entry.retryAfter <= .now else { return nil }
        entries[id] = entry
        entry.task = Task {
            defer { entry.task = nil }
            do {
                let data = try await client.emojiImage(id: id)
                let artwork = try await EmojiDecoder.shared.decode(data)
                try Task.checkCancellation()
                retain(artwork, for: id)
                entry.artwork = artwork
            } catch {
                if !Task.isCancelled { entry.retryAfter = .now.addingTimeInterval(10) }
            }
        }
        return nil
    }
    /// Keep the decoded result alive across the asynchronous handoff to SwiftUI. A discretionary
    /// cache can discard it before the observing view gets its first opportunity to draw it.
    private func retain(_ artwork: EmojiArtwork, for id: String) {
        lastUse &+= 1
        cache[id] = CachedArtwork(artwork: artwork, lastUse: lastUse)
        cachedBytes += artwork.byteCount
        guard cachedBytes > cacheByteLimit || cache.count > 512 else { return }
        for (key, older) in cache.sorted(by: { $0.value.lastUse < $1.value.lastUse }) where key != id {
            cache[key] = nil
            cachedBytes -= older.artwork.byteCount
            if cachedBytes <= cacheByteLimit && cache.count <= 512 { break }
        }
    }
}

struct EmojiImage: View {
    let artwork: EmojiArtwork
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = true

    private var poster: some View { Image(decorative: artwork.poster, scale: 1).resizable().scaledToFit() }

    var body: some View {
        if artwork.isAnimated && !reduceMotion {
            poster.opacity(visible ? 0 : 1).overlay {
                if visible { EmojiPlayback(artwork: artwork) }
            }
            .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        } else { poster }
    }
}

private struct EmojiPlayback: NSViewRepresentable {
    let artwork: EmojiArtwork

    final class Player: NSView {
        var artwork: EmojiArtwork? {
            didSet { if artwork !== oldValue { play() } }
        }

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); play() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func play() {
            guard let layer else { return }
            layer.removeAnimation(forKey: "frames")
            guard let artwork, window != nil else { return }
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.values = artwork.frames + [artwork.frames.last!]
            animation.keyTimes = (artwork.keyTimes + [1]).map { NSNumber(value: $0) }
            animation.calculationMode = .discrete
            animation.duration = artwork.duration
            animation.repeatCount = artwork.plays
            layer.contentsGravity = .resizeAspect
            layer.contents = artwork.frames.last
            layer.add(animation, forKey: "frames")
        }
    }

    func makeNSView(context: Context) -> Player {
        let player = Player()
        player.layer = CALayer()
        player.wantsLayer = true
        player.setAccessibilityElement(false)
        return player
    }

    func updateNSView(_ player: Player, context: Context) { player.artwork = artwork }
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
                                else if let artwork = emoji?.artwork(named: name) {
                                    EmojiImage(artwork: artwork).frame(width: 22, height: 22)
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
