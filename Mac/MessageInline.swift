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

    static func text(_ source: String, size: CGFloat = NSFont.systemFontSize) -> Text {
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
        guard !formulas.isEmpty else { return Text(formatted) }

        var remaining = formatted[formatted.startIndex..<formatted.endIndex]
        var result = Text(verbatim: "")
        for formula in formulas {
            guard let range = remaining.range(of: marker) else { break }
            let prefix = Text(AttributedString(remaining[..<range.lowerBound]))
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
        return Text("\(result)\(Text(AttributedString(remaining)))")
    }
}
