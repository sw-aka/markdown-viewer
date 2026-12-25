import AppKit

/// Lightweight regex-based syntax colouring for the Markdown source.
enum MarkdownHighlighter {
    static let baseFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    static let boldFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)

    static var paragraphStyle: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.2
        return style
    }

    static var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: baseFont, .foregroundColor: NSColor.textColor, .paragraphStyle: paragraphStyle]
    }

    private struct Rule {
        let regex: NSRegularExpression
        let attributes: [NSAttributedString.Key: Any]
        var group = 0
    }

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = [.anchorsMatchLines]) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    /// Patterns that match within one line.
    private static let rules: [Rule] = [
        Rule(regex: regex(#"^#{1,6}[ \t].*$"#), attributes: [.font: boldFont, .foregroundColor: NSColor.systemBlue]),
        Rule(regex: regex(#"^(?:[ \t]*)(?:[-*+]|\d+[.)])(?=[ \t])"#), attributes: [.foregroundColor: NSColor.systemOrange]),
        Rule(regex: regex(#"^[ \t]*>.*$"#), attributes: [.foregroundColor: NSColor.secondaryLabelColor]),
        Rule(regex: regex(#"^[ \t]*(?:[-*_][ \t]*){3,}$"#), attributes: [.foregroundColor: NSColor.tertiaryLabelColor]),
        Rule(regex: regex(#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#), attributes: [.font: boldFont]),
        Rule(regex: regex(#"(?<![*\w])([*_])(?=\S)([^*_\n]+?)(?<=\S)\1(?![*\w])"#), attributes: [.obliqueness: 0.15]),
        Rule(regex: regex(#"~~(?=\S).+?(?<=\S)~~"#), attributes: [.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: NSColor.secondaryLabelColor]),
        Rule(regex: regex(#"!?\[[^\]\n]*\]\([^)\n]*\)"#), attributes: [.foregroundColor: NSColor.systemPurple]),
        Rule(regex: regex(#"<\/?[a-zA-Z][^>\n]*>"#), attributes: [.foregroundColor: NSColor.systemTeal]),
        Rule(regex: regex(#"`[^`\n]+`"#), attributes: [.foregroundColor: NSColor.systemPink]),
        Rule(regex: regex(#"\$`[^`\n]+`\$"#), attributes: [.foregroundColor: NSColor.systemGreen]),
    ]

    /// Processor time that one pass may take. Ordinary text needs far less.
    /// Some patterns take quadratic time on unusual text, such as thousands of
    /// "[", and this runs on the main thread with every change.
    static let timeLimit: Duration = .milliseconds(400)
    /// The time is checked after so many characters.
    private static let partLength = 4096

    /// Time this thread has worked, so that a busy Mac does not cost colours.
    private static var workedTime: Duration { .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))) }

    static func highlight(_ storage: NSTextStorage) {
        let full = NSRange(location: 0, length: storage.length)
        // Very large documents only get base styling to keep typing smooth.
        storage.beginEditing()
        storage.setAttributes(baseAttributes, range: full)
        if storage.length < 400_000 {
            let string = storage.string
            highlightLines(of: storage, string: string)
            for range in mathBlocks(in: string as NSString) {
                storage.addAttributes([.foregroundColor: NSColor.systemGreen], range: range)
            }
            for range in codeBlocks(in: string as NSString) {
                storage.addAttributes([.foregroundColor: NSColor.systemBrown], range: range)
            }
        }
        storage.endEditing()
    }

    private static func highlightLines(of storage: NSTextStorage, string: String) {
        let text = string as NSString
        let end = workedTime + timeLimit
        var start = 0
        while start < text.length {
            let part = nextPart(of: text, from: start)
            start = NSMaxRange(part)
            for rule in rules {
                guard workedTime < end else { return }
                // A very long line is cut: see what is around the part, so that
                // "^" does not match at the cut.
                rule.regex.enumerateMatches(in: string, options: [.withoutAnchoringBounds, .withTransparentBounds], range: part) { match, _, _ in
                    guard let range = match?.range(at: rule.group), range.location != NSNotFound else { return }
                    storage.addAttributes(rule.attributes, range: range)
                }
            }
        }
    }

    /// Whole lines, or a piece of a very long line.
    private static func nextPart(of text: NSString, from start: Int) -> NSRange {
        let end = start + partLength
        guard end < text.length else { return NSRange(location: start, length: text.length - start) }
        let newline = text.range(of: "\n", options: .backwards, range: NSRange(location: start, length: partLength))
        if newline.location != NSNotFound { return NSRange(location: start, length: NSMaxRange(newline) - start) }
        return NSRange(location: start, length: partLength)
    }

    /// `$$` to the next `$$`, over any number of lines.
    private static func mathBlocks(in text: NSString) -> [NSRange] {
        var blocks: [NSRange] = []
        var start = 0
        func next(from location: Int) -> Int? {
            guard location < text.length else { return nil }
            let found = text.range(of: "$$", options: .literal, range: NSRange(location: location, length: text.length - location))
            return found.location == NSNotFound ? nil : found.location
        }
        while let open = next(from: start), let close = next(from: open + 3) {
            blocks.append(NSRange(location: open, length: close + 2 - open))
            start = close + 2
        }
        return blocks
    }

    /// From a line that starts with ``` or ~~~ to the next line with only that.
    private static func codeBlocks(in text: NSString) -> [NSRange] {
        var blocks: [NSRange] = []
        var open: (marker: unichar, start: Int)?
        var lineStart = 0
        while lineStart < text.length {
            var next = 0, lineEnd = 0
            text.getLineStart(nil, end: &next, contentsEnd: &lineEnd, for: NSRange(location: lineStart, length: 0))
            var index = lineStart
            func skipSpace() { while index < lineEnd, text.character(at: index) == 0x20 || text.character(at: index) == 0x09 { index += 1 } }
            skipSpace()
            if index + 3 <= lineEnd {
                let marker = text.character(at: index)
                if marker == 0x60 || marker == 0x7E, text.character(at: index + 1) == marker, text.character(at: index + 2) == marker {
                    index += 3
                    if let block = open {
                        skipSpace()
                        if marker == block.marker, index == lineEnd {
                            blocks.append(NSRange(location: block.start, length: lineEnd - block.start))
                            open = nil
                        }
                    } else {
                        open = (marker, lineStart)
                    }
                }
            }
            lineStart = next
        }
        return blocks
    }
}
