import AppKit
import SwiftMath
import SwiftUI

@MainActor
enum MessageInline {
    // Consume escapes, code spans and link destinations before looking for math.
    // The closing dollar rules keep pairs of prices such as "$5 and $10" literal.
    private static let tokens = try! NSRegularExpression(pattern: #"""
        (?x)
        \x24\x60([^\x60\n]+)\x60\x24
        | \\\((.+?)\\\)
        | \\[^\n]
        | (?<!\x60)(\x60+)(?!\x60)[\s\S]*?(?<!\x60)\3(?!\x60)
        | \]\((?:\\.|[^()\n]|\([^()\n]*\))*\)
        | (?<!\$)\$(?![\s$])((?:\\[^\n]|(?!\]\()[^\\$\x60\n])+?)(?<!\s)\$(?![\d$])
        """#)
    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let shortcodes = try! NSRegularExpression(pattern: #":([a-zA-Z0-9_+-]+):"#)

    struct Formula {
        let source: String
        let latex: String
    }

    static func prepare(_ source: String, marker: String) -> (String, [Formula]) {
        guard source.contains("$") || source.contains(#"\("#) else { return (source, []) }
        var formulas: [Formula] = []
        var markdown = ""
        var start = source.startIndex
        for match in tokens.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let content = [1, 2, 4].compactMap({ Range(match.range(at: $0), in: source) }).first,
                  let range = Range(match.range, in: source) else { continue }
            markdown += source[start..<range.lowerBound] + marker
            formulas.append(Formula(source: String(source[range]), latex: String(source[content])))
            start = range.upperBound
        }
        markdown += source[start...]
        return (markdown, formulas)
    }

    private enum Piece {
        case literal(Text)
        case shortcode(String, Text)
    }

    private final class Prepared {
        let pieces: [Piece]
        let hasLinks: Bool
        init(pieces: [Piece], hasLinks: Bool) { self.pieces = pieces; self.hasLinks = hasLinks }
    }

    // Parsed content and typeset formulas are independent of the current workspace's emoji catalog.
    private static let prepared: NSCache<NSString, Prepared> = {
        let cache = NSCache<NSString, Prepared>()
        cache.countLimit = 1024
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    static func clearCache() { prepared.removeAllObjects() }

    static func text(_ source: String, size: CGFloat = NSFont.systemFontSize, emoji: EmojiStore? = nil) -> Text {
        render(source, size: size, emoji: emoji).text
    }

    struct Rendered {
        var text = Text(verbatim: "")
        var animated: [String: EmojiArtwork] = [:]
        let hasLinks: Bool
    }

    static func render(_ source: String, size: CGFloat, emoji: EmojiStore?, animate: Bool = false) -> Rendered {
        let content = parsed(source, size: size)
        var result = Rendered(hasLinks: content.hasLinks)
        for piece in content.pieces {
            let text: Text
            switch piece {
            case let .literal(literal): text = literal
            case let .shortcode(name, fallback):
                if let artwork = emoji?.artwork(named: name) {
                    if animate && artwork.isAnimated {
                        result.animated[name] = artwork
                        text = artwork.glyph(name: name, size: size + 1, placeholder: true).customAttribute(InlineEmoji(name: name))
                    } else { text = artwork.glyph(name: name, size: size + 1) }
                } else { text = fallback }
            }
            if content.pieces.count == 1 { result.text = text }
            else { result.text = Text("\(result.text)\(text)") }
        }
        return result
    }

    private static func parsed(_ source: String, size: CGFloat) -> Prepared {
        let key = "\(size)|\(source)" as NSString
        if let cached = prepared.object(forKey: key) { return cached }
        var marker = "\u{fffc}"
        while source.contains(marker) { marker += "\u{fffc}" }
        let (markdown, formulas) = prepare(source, marker: marker)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var formatted = (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
        let visible = String(formatted.characters)
        for match in links?.matches(in: visible, range: NSRange(visible.startIndex..., in: visible)) ?? [] {
            guard let url = match.url, ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? ""),
                  let str = Range(match.range, in: visible), let range = Range(str, in: formatted),
                  formatted[range].link == nil else { continue }
            formatted[range].link = url
        }
        let hasLinks = formatted.runs.contains { $0.link != nil }
        var remaining = formatted[formatted.startIndex..<formatted.endIndex]
        var pieces: [Piece] = []
        for formula in formulas {
            guard let range = remaining.range(of: marker) else { break }
            append(remaining[..<range.lowerBound], to: &pieces)
            var math = MathImage(latex: formula.latex, fontSize: size, textColor: .black, labelMode: .text)
            let (_, image, layout) = math.asImage()
            var equation = Text(verbatim: formula.source)
            if let image, let layout, image.size.width > 0, image.size.height > 0 {
                let glyph = Image(nsImage: image).renderingMode(.template)
                equation = Text(glyph).baselineOffset(-layout.descent).accessibilityLabel(formula.latex)
            }
            pieces.append(.literal(equation))
            remaining = remaining[range.upperBound...]
        }
        append(remaining, to: &pieces)
        let result = Prepared(pieces: pieces, hasLinks: hasLinks)
        prepared.setObject(result, forKey: key, cost: source.utf8.count + 128 * pieces.count)
        return result
    }

    private static func append(_ slice: AttributedSubstring, to pieces: inout [Piece]) {
        guard !slice.characters.isEmpty else { return }
        let string = AttributedString(slice)
        guard string.runs.contains(where: { $0.link != nil }) || string.characters.contains(":") else {
            pieces.append(.literal(Text(string)))
            return
        }
        for run in string.runs {
            let part = AttributedString(string[run.range])
            if run.link != nil {
                pieces.append(.literal(Text(part).customAttribute(MessageLink())))
                continue
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                pieces.append(.literal(Text(part)))
                continue
            }
            let visible = String(part.characters)
            var start = part.startIndex
            for match in shortcodes.matches(in: visible, range: NSRange(visible.startIndex..., in: visible)) {
                guard let token = Range(match.range, in: visible), let range = Range(token, in: part),
                      let captured = Range(match.range(at: 1), in: visible) else { continue }
                let name = String(visible[captured])
                if start < range.lowerBound { pieces.append(.literal(Text(AttributedString(part[start..<range.lowerBound])))) }
                if let unicode = EmojiChooser.unicode(for: name) { pieces.append(.literal(Text(verbatim: unicode))) }
                else { pieces.append(.shortcode(name, Text(AttributedString(part[range])))) }
                start = range.upperBound
            }
            if start < part.endIndex { pieces.append(.literal(Text(AttributedString(part[start...])))) }
        }
    }
}

private struct InlineEmoji: TextAttribute { let name: String }

private struct MessageLink: TextAttribute {}

struct MessageText: View {
    let source: String
    var prefix = ""
    var size = NSFont.systemFontSize
    @Environment(EmojiStore.self) private var emoji: EmojiStore?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion: Bool

    var body: some View {
        let rendered = MessageInline.render(source, size: size, emoji: emoji, animate: !reduceMotion)
        let text = Text("\(Text(verbatim: prefix))\(rendered.text)")
        let linked = Group { if rendered.hasLinks { text.modifier(LinkPointer()) } else { text } }
        if rendered.animated.isEmpty { linked }
        else {
            linked.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { proxy in
                    let placements = layouts.flatMap { anchored in
                        let origin = proxy[anchored.origin]
                        return anchored.layout.flatMap { line in
                            line.flatMap { run -> [(EmojiArtwork, CGRect)] in
                                guard let name = run[InlineEmoji.self]?.name, let artwork = rendered.animated[name] else { return [] }
                                return run.map { (artwork, $0.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)) }
                            }
                        }
                    }
                    ForEach(Array(placements.enumerated()), id: \.offset) { _, placement in
                        let (artwork, rect) = placement
                        EmojiImage(artwork: artwork)
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                    }
                }
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

struct MessageLinkRects: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

/// Use SwiftUI's actual wrapped glyph positions and leave text selection and link activation to Text.
private struct LinkPointer: ViewModifier {
    // Layout writes the hit regions; pointer events read them. Moving a link
    // during scrolling must not invalidate the text and trigger another layout.
    private final class Regions { var rects: [CGRect] = [] }
    @State private var regions = Regions()
    @State private var overLink = false

    func body(content: Content) -> some View {
        content.backgroundPreferenceValue(Text.LayoutKey.self) { layouts in
            GeometryReader { proxy in
                let rects = layouts.flatMap { anchored in
                    let origin = proxy[anchored.origin]
                    return anchored.layout.flatMap { line in
                        line.compactMap { run in
                            run[MessageLink.self] == nil ? nil : run.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)
                        }
                    }
                }
                Color.clear
                    .onChange(of: rects, initial: true) { _, bounds in regions.rects = bounds }
                    .preference(key: MessageLinkRects.self, value: rects)
            }
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): overLink = regions.rects.contains { $0.contains(point) }
            case .ended: overLink = false
            }
        }
        .pointerStyle(overLink ? .link : nil)
    }
}
