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

    static func text(_ source: String, size: CGFloat = NSFont.systemFontSize, emoji: EmojiStore? = nil) -> Text {
        render(source, size: size, emoji: emoji).text
    }

    static func render(_ source: String, size: CGFloat, emoji: EmojiStore?) -> (text: Text, hasLinks: Bool) {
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
        guard !formulas.isEmpty else { return (fragment(remaining, size: size, emoji: emoji), hasLinks) }
        var result = Text(verbatim: "")
        for formula in formulas {
            guard let range = remaining.range(of: marker) else { break }
            let prefix = fragment(remaining[..<range.lowerBound], size: size, emoji: emoji)
            var math = MathImage(latex: formula.latex, fontSize: size, textColor: .black, labelMode: .text)
            let (_, image, layout) = math.asImage()
            var equation = Text(verbatim: formula.source)
            if let image, let layout, image.size.width > 0, image.size.height > 0 {
                let glyph = Image(nsImage: image).renderingMode(.template)
                equation = Text(glyph).baselineOffset(-layout.descent).accessibilityLabel(formula.latex)
            }
            result = Text("\(result)\(prefix)\(equation)")
            remaining = remaining[range.upperBound...]
        }
        return (Text("\(result)\(fragment(remaining, size: size, emoji: emoji))"), hasLinks)
    }

    private static func fragment(_ slice: AttributedSubstring, size: CGFloat, emoji: EmojiStore?) -> Text {
        let string = AttributedString(slice)
        guard string.runs.contains(where: { $0.link != nil }) || string.characters.contains(":") else { return Text(string) }
        var result = Text(verbatim: "")
        for run in string.runs {
            let part = AttributedString(string[run.range])
            if run.link != nil {
                let linked = Text(part).customAttribute(MessageLink())
                result = Text("\(result)\(linked)")
                continue
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                result = Text("\(result)\(Text(part))")
                continue
            }
            let visible = String(part.characters)
            var start = part.startIndex
            for match in shortcodes.matches(in: visible, range: NSRange(visible.startIndex..., in: visible)) {
                guard let token = Range(match.range, in: visible), let range = Range(token, in: part),
                      let captured = Range(match.range(at: 1), in: visible) else { continue }
                let name = String(visible[captured])
                guard let glyph = EmojiChooser.unicode(for: name).map({ Text(verbatim: $0) })
                        ?? emoji?.glyph(named: name, size: size + 1) else { continue }
                let prefix = Text(AttributedString(part[start..<range.lowerBound]))
                result = Text("\(result)\(prefix)\(glyph)")
                start = range.upperBound
            }
            result = Text("\(result)\(Text(AttributedString(part[start...])))")
        }
        return result
    }
}

private struct MessageLink: TextAttribute {}

struct MessageText: View {
    let source: String
    var prefix = ""
    var size = NSFont.systemFontSize
    @Environment(EmojiStore.self) private var emoji: EmojiStore?

    var body: some View {
        let rendered = MessageInline.render(source, size: size, emoji: emoji)
        let text = Text("\(Text(verbatim: prefix))\(rendered.text)")
        if rendered.hasLinks { text.modifier(LinkPointer()) } else { text }
    }
}

struct MessageLinkRects: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

/// Use SwiftUI's actual wrapped glyph positions and leave text selection and link activation to Text.
private struct LinkPointer: ViewModifier {
    @State private var rects: [CGRect] = []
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
                Color.clear.preference(key: MessageLinkRects.self, value: rects)
            }
        }
        .onPreferenceChange(MessageLinkRects.self) { rects = $0 }
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): overLink = rects.contains { $0.contains(point) }
            case .ended: overLink = false
            }
        }
        .pointerStyle(overLink ? .link : nil)
    }
}
