#if MFLOW_TRANSCRIPT_BENCHMARK
import AppKit
@testable import MFlow
@testable import MFlowCore

/// Native counterpart of the scroll fixture's grouped messages, with inline
/// Markdown, initials avatars and at most one known-size image per post.
@MainActor
final class NativeScrollCell: NSTableCellView {
    private static let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    private static let headerHeight = ceil(font.ascender - font.descender)
    private static let inset: CGFloat = 8 + 10
    private static let leading = inset + 30 + 9
    private static func bodyTop(grouped: Bool) -> CGFloat { grouped ? 2 : 7 + headerHeight + 4 }
    private static let colors: [NSColor] = [.systemTeal, .systemPurple, .systemIndigo, .systemBlue, .systemPink, .systemBrown]

    private let header = NSTextField(labelWithString: "")
    private let message = NativeScrollCell.makeMessageField()
    private let preview = NSImageView()
    private var initials = NSAttributedString(string: "")
    private var tint = NSColor.clear
    private var grouped = false
    private var file: MMFile?
    private weak var attachments: AttachmentStore?
    private var loading: Task<Void, Never>?
    private var lease: AttachmentOriginalLease?

    private(set) var postID: String?
    var showsPreview: Bool { preview.image != nil && previewRect.intersects(visibleRect) }
    var previewRect: NSRect {
        guard let file else { return .zero }
        let size = Self.imageSize(file, width: bounds.width)
        let y = max(Self.bodyTop(grouped: grouped), bounds.height - (grouped ? 2 : 4) - size.height)
        return NSRect(x: Self.leading, y: y, width: size.width, height: size.height)
    }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.wantsLayer = true
        preview.layer?.cornerRadius = 11
        preview.layer?.masksToBounds = true
        preview.layer?.borderWidth = 0.7
        preview.layer?.borderColor = NSColor.separatorColor.cgColor
        preview.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        addSubview(header)
        addSubview(message)
        addSubview(preview)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic cell") }
    deinit { loading?.cancel() }

    private static func makeMessageField() -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = font
        field.isSelectable = true
        field.allowsEditingTextAttributes = true
        return field
    }

    private static let sizingField = makeMessageField()
    private static let paragraphs: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 1024
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    static func clearCache() { paragraphs.removeAllObjects() }

    // Share the formatted text between height measurement and display, just
    // as MessageInline reuses parsed paragraphs on the SwiftUI path.
    private static func paragraph(_ source: String) -> NSAttributedString {
        let key = source as NSString
        if let hit = paragraphs.object(forKey: key) { return hit }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var text = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        MessageInline.addLinks(to: &text)
        let result = NSMutableAttributedString(string: "")
        for run in text.runs {
            let intent = run.inlinePresentationIntent
            let weight: NSFont.Weight = intent?.contains(.stronglyEmphasized) == true ? .bold : .regular
            var face = intent?.contains(.code) == true
                ? NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: weight)
                : NSFont.systemFont(ofSize: font.pointSize, weight: weight)
            if intent?.contains(.emphasized) == true { face = NSFontManager.shared.convert(face, toHaveTrait: .italicFontMask) }
            var attributes: [NSAttributedString.Key: Any] = [.font: face, .foregroundColor: NSColor.labelColor]
            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor.linkColor
            }
            let value = String(text[run.range].characters)
            result.append(NSAttributedString(string: value, attributes: attributes))
        }
        paragraphs.setObject(result, forKey: key, cost: source.utf8.count + 128 * text.runs.count)
        return result
    }

    private static func imageSize(_ file: MMFile, width: CGFloat) -> NSSize {
        let ratio = CGFloat(file.imageAspectRatio ?? 4.0 / 3.0)
        let w = min(500, max(1, width - leading - inset), 500 * ratio)
        return NSSize(width: w, height: w / ratio)
    }

    private static func fieldWidth(_ width: CGFloat) -> CGFloat { max(1, width - leading - inset + 4) }

    static func height(for post: MMPost, width: CGFloat, grouped: Bool) -> CGFloat {
        var height = bodyTop(grouped: grouped)
        if !post.message.isEmpty {
            sizingField.attributedStringValue = paragraph(post.message)
            let rect = NSRect(x: 0, y: 0, width: fieldWidth(width), height: CGFloat.greatestFiniteMagnitude)
            height += sizingField.cell!.cellSize(forBounds: rect).height
        }
        if let file = post.files.first {
            if !post.message.isEmpty { height += 4 }
            height += imageSize(file, width: width).height
        }
        return max(grouped ? 23 : 41, ceil(height + (grouped ? 2 : 4)))
    }

    func bind(_ post: MMPost, store: ChatStore, grouped: Bool) {
        setVisible(false)
        postID = post.id
        attachments = store.attachments
        file = post.files.first
        preview.isHidden = file == nil
        self.grouped = grouped
        header.isHidden = grouped
        if !grouped { bindHeader(post, store: store) }
        message.isHidden = post.message.isEmpty
        if !post.message.isEmpty { message.attributedStringValue = Self.paragraph(post.message) }
        needsLayout = true
        needsDisplay = true
    }

    private func bindHeader(_ post: MMPost, store: ChatStore) {
        let author = store.users[post.userID]?.displayName ?? post.userID
        let words = author.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        let letters = words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
        initials = NSAttributedString(string: letters.isEmpty ? "?" : letters, attributes: [
            .font: NSFont.systemFont(ofSize: 30 * 0.37, weight: .semibold), .foregroundColor: NSColor.white])
        tint = Self.colors[post.userID.utf8.reduce(0) { ($0 + Int($1)) % Self.colors.count }]
        let title = NSMutableAttributedString(string: author, attributes: [
            .font: NSFont.systemFont(ofSize: Self.font.pointSize, weight: .semibold), .foregroundColor: NSColor.labelColor])
        title.append(NSAttributedString(string: "  " + post.createdAt.formatted(date: .omitted, time: .shortened),
            attributes: [.font: NSFont.preferredFont(forTextStyle: .caption1), .foregroundColor: NSColor.secondaryLabelColor]))
        header.attributedStringValue = title
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !grouped else { return }
        let avatar = NSRect(x: Self.inset, y: 7, width: 30, height: 30)
        tint.setFill()
        NSBezierPath(ovalIn: avatar).fill()
        let size = initials.size()
        initials.draw(at: NSPoint(x: avatar.midX - size.width / 2, y: avatar.midY - size.height / 2))
    }

    override func layout() {
        super.layout()
        // The table sets the measured row height. Use it to place the wrapped
        // text and preview without remeasuring a paragraph on reuse.
        let left = Self.leading - 2 // compensate for NSTextField's text inset
        let width = Self.fieldWidth(bounds.width)
        header.frame = NSRect(x: left, y: 7, width: width, height: Self.headerHeight)
        preview.frame = previewRect
        let top = Self.bodyTop(grouped: grouped)
        let bottom = file == nil ? bounds.height - (grouped ? 2 : 4) : preview.frame.minY - 4
        message.frame = NSRect(x: left, y: top, width: width, height: max(0, bottom - top))
    }

    func setVisible(_ visible: Bool) {
        guard visible else {
            loading?.cancel()
            loading = nil
            lease = nil
            preview.image = nil
            return
        }
        guard loading == nil, let file, let attachments, let window, bounds.width > 0 else { return }
        let size = Self.imageSize(file, width: bounds.width)
        let width = Int(ceil(size.width * window.backingScaleFactor))
        let renderer = AttachmentRenderer.shared
        if let url = attachments.thumbnailURL(for: file), let hit = renderer.cachedImage(url, pixelWidth: width) {
            preview.image = NSImage(cgImage: hit, size: size)
        }
        // Keep the ordinary on-screen file lease even for a memory-cache hit.
        loading = Task { [weak self] in
            guard !Task.isCancelled,
                  let lease = await attachments.acquireVisibleThumbnail(file, allowOriginal: true, preferPreview: true),
                  !Task.isCancelled else { return }
            self?.lease = lease
            guard self?.preview.image == nil,
                  let image = await renderer.image(lease.url, pdf: false, pixelWidth: width),
                  !Task.isCancelled else { return }
            self?.preview.image = NSImage(cgImage: image, size: size)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        setVisible(false)
        postID = nil
        file = nil
        attachments = nil
    }
}
#endif
