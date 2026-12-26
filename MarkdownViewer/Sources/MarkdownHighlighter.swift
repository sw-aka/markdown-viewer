import AppKit

/// Lightweight regex-based syntax colouring for the Markdown source.
enum MarkdownHighlighter {
    /// The font at a text size, where 1 is the normal one.
    static func font(scale: Double, weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedSystemFont(ofSize: 13 * TextSize.clamped(scale), weight: weight)
    }

    /// Colours of the syntax. The system's own colours are made for shapes and
    /// large text: on white most of them have a contrast of 2:1 to 4:1. These
    /// have at least 4.5:1, and 7:1 with Increase Contrast in light mode.
    enum Palette {
        static let heading = Shades(light: 0x0969DA, highContrast: 0x0A3069, dark: 0x58A6FF)
        static let list = Shades(light: 0x953800, highContrast: 0x702C00, dark: 0xF0883E)
        /// Quotes, struck text and rules.
        static let muted = Shades(light: 0x59636E, highContrast: 0x3D444D, dark: 0xA5ADB6)
        static let link = Shades(light: 0x8250DF, highContrast: 0x512A97, dark: 0xC297FF)
        static let html = Shades(light: 0x0F6E75, highContrast: 0x0B4F54, dark: 0x39C5CF)
        static let code = Shades(light: 0xBF3989, highContrast: 0x772057, dark: 0xF778BA)
        static let math = Shades(light: 0x1A7F37, highContrast: 0x044F1E, dark: 0x56D364)
        static let codeBlock = Shades(light: 0x7D4E00, highContrast: 0x5C3A00, dark: 0xD4A72C)
        static let all = [heading, list, muted, link, html, code, math, codeBlock]

        struct Shades {
            let light, highContrast, dark: NSColor
            let color: NSColor

            init(light: Int, highContrast: Int, dark: Int) {
                func rgb(_ value: Int) -> NSColor {
                    NSColor(srgbRed: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
                }
                let (light, highContrast, dark) = (rgb(light), rgb(highContrast), rgb(dark))
                (self.light, self.highContrast, self.dark) = (light, highContrast, dark)
                // AppKit may ask from any thread.
                color = NSColor(name: nil) { @Sendable appearance in
                    switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
                    case .darkAqua, .accessibilityHighContrastDarkAqua: dark
                    case .accessibilityHighContrastAqua: highContrast
                    default: light
                    }
                }
            }
        }
    }

    static var paragraphStyle: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.2
        return style
    }

    static func baseAttributes(scale: Double) -> [NSAttributedString.Key: Any] {
        [.font: font(scale: scale), .foregroundColor: NSColor.textColor, .paragraphStyle: paragraphStyle]
    }

    private struct Rule {
        let regex: NSRegularExpression
        let attributes: [NSAttributedString.Key: Any]
        var isBold = false
        var group = 0
    }

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = [.anchorsMatchLines]) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    /// Patterns that match within one line. They must not depend on other lines:
    /// an edit colours only the lines it touches. What spans lines is in `Blocks`.
    private static let rules: [Rule] = [
        Rule(regex: regex(#"^#{1,6}[ \t].*$"#), attributes: [.foregroundColor: Palette.heading.color], isBold: true),
        Rule(regex: regex(#"^(?:[ \t]*)(?:[-*+]|\d+[.)])(?=[ \t])"#), attributes: [.foregroundColor: Palette.list.color]),
        Rule(regex: regex(#"^[ \t]*>.*$"#), attributes: [.foregroundColor: Palette.muted.color]),
        Rule(regex: regex(#"^[ \t]*(?:[-*_][ \t]*){3,}$"#), attributes: [.foregroundColor: Palette.muted.color]),
        Rule(regex: regex(#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#), attributes: [:], isBold: true),
        Rule(regex: regex(#"(?<![*\w])([*_])(?=\S)([^*_\n]+?)(?<=\S)\1(?![*\w])"#), attributes: [.obliqueness: 0.15]),
        Rule(regex: regex(#"~~(?=\S).+?(?<=\S)~~"#), attributes: [.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: Palette.muted.color]),
        Rule(regex: regex(#"!?\[[^\]\n]*\]\([^)\n]*\)"#), attributes: [.foregroundColor: Palette.link.color]),
        Rule(regex: regex(#"<\/?[a-zA-Z][^>\n]*>"#), attributes: [.foregroundColor: Palette.html.color]),
        Rule(regex: regex(#"`[^`\n]+`"#), attributes: [.foregroundColor: Palette.code.color]),
        Rule(regex: regex(#"\$`[^`\n]+`\$"#), attributes: [.foregroundColor: Palette.math.color]),
    ]

    /// Processor time that one pass may take. Ordinary text needs far less.
    /// Some patterns take quadratic time on unusual text, such as thousands of
    /// "[", and this runs on the main thread with every change.
    static let timeLimit: Duration = .milliseconds(400)
    /// The time is checked after so many characters.
    private static let partLength = 4096

    /// Time this thread has worked, so that a busy Mac does not cost colours.
    private static var workedTime: Duration { .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))) }

    /// The blocks of a text that can span lines.
    struct Blocks {
        let length: Int
        /// Very large documents only get base styling to keep typing smooth.
        var isColored: Bool { length < 400_000 }
        private(set) var math: [NSRange] = [], code: [NSRange] = []

        init(in text: NSString) {
            length = text.length
            guard isColored else { return }
            math = mathBlocks(in: text)
            code = codeBlocks(in: text)
        }
    }

    static func highlight(_ storage: NSTextStorage, scale: Double = 1) {
        highlight(NSRange(location: 0, length: storage.length), of: storage, blocks: Blocks(in: storage.string as NSString), scale: scale)
    }

    /// Colours a range from `lines(around:in:)` as if the whole text was coloured.
    static func highlight(_ lines: NSRange, of storage: NSTextStorage, blocks: Blocks, scale: Double = 1) {
        storage.beginEditing()
        storage.setAttributes(baseAttributes(scale: scale), range: lines)
        if blocks.isColored {
            highlightLines(lines, of: storage, string: storage.string, boldFont: font(scale: scale, weight: .bold))
            for range in blocks.math.compactMap(lines.intersection) {
                storage.addAttributes([.foregroundColor: Palette.math.color], range: range)
            }
            for range in blocks.code.compactMap(lines.intersection) {
                storage.addAttributes([.foregroundColor: Palette.codeBlock.color], range: range)
            }
        }
        storage.endEditing()
    }

    /// The whole lines that a range touches. A very long line is coloured in
    /// parts, which are the same up to the one before the range.
    static func lines(around range: NSRange, in text: NSString) -> NSRange {
        let before = text.range(of: "\n", options: [.literal, .backwards], range: NSRange(location: 0, length: range.location))
        let lineStart = before.location == NSNotFound ? 0 : NSMaxRange(before)
        let start = lineStart + max(0, (range.location - lineStart) / partLength - 1) * partLength
        let rest = NSRange(location: NSMaxRange(range), length: text.length - NSMaxRange(range))
        let after = text.range(of: "\n", options: .literal, range: rest)
        return NSRange(location: start, length: (after.location == NSNotFound ? text.length : NSMaxRange(after)) - start)
    }

    private static func highlightLines(_ lines: NSRange, of storage: NSTextStorage, string: String, boldFont: NSFont) {
        let text = string as NSString
        let end = workedTime + timeLimit
        var start = lines.location
        while start < NSMaxRange(lines) {
            let part = nextPart(of: text, from: start, to: NSMaxRange(lines))
            start = NSMaxRange(part)
            for rule in rules {
                guard workedTime < end else { return }
                // A very long line is cut: see what is around the part, so that
                // "^" does not match at the cut.
                rule.regex.enumerateMatches(in: string, options: [.withoutAnchoringBounds, .withTransparentBounds], range: part) { match, _, _ in
                    guard let range = match?.range(at: rule.group), range.location != NSNotFound else { return }
                    storage.addAttributes(rule.attributes, range: range)
                    if rule.isBold { storage.addAttribute(.font, value: boldFont, range: range) }
                }
            }
        }
    }

    /// Whole lines, or a piece of a very long line.
    private static func nextPart(of text: NSString, from start: Int, to end: Int) -> NSRange {
        guard start + partLength < end else { return NSRange(location: start, length: end - start) }
        let newline = text.range(of: "\n", options: [.literal, .backwards], range: NSRange(location: start, length: partLength))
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

    private static func isSpace(_ character: unichar) -> Bool { character == 0x20 || character == 0x09 }

    /// From a line that starts with ``` or ~~~ to the next line with only that.
    private static func codeBlocks(in text: NSString) -> [NSRange] {
        var blocks: [NSRange] = []
        var open: (marker: unichar, start: Int)?
        var lineStart = 0
        while lineStart < text.length {
            var next = 0, lineEnd = 0
            text.getLineStart(nil, end: &next, contentsEnd: &lineEnd, for: NSRange(location: lineStart, length: 0))
            var index = lineStart
            // Not `||` with the text on its right: Xcode 26 takes that for a data race.
            func skipSpace() { while index < lineEnd, isSpace(text.character(at: index)) { index += 1 } }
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

/// Keeps the colours of a text right while it is edited. An edit colours the
/// lines it touches, and those that are now in a block or no longer in one.
final class LiveHighlighter: NSObject, @MainActor NSTextStorageDelegate {
    /// The blocks of the text that was coloured last.
    private var blocks: MarkdownHighlighter.Blocks?
    /// What was edited since then, as a range of the present text, and by how
    /// much the text grew.
    private var edited: NSRange?
    private var growth = 0
    private var scale = 1.0

    /// Only notes the edit. Changing attributes here would interfere with it.
    /// After processing, AppKit gives the whole of a very long line as edited.
    func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        growth += delta
        guard let before = edited else { edited = editedRange; return }
        let start = min(before.location, editedRange.location)
        edited = NSRange(start..<max(NSMaxRange(before) + delta, NSMaxRange(editedRange)))
    }

    /// Call after every edit, once the text view is done with it.
    func update(_ storage: NSTextStorage, scale: Double = 1) {
        let text = storage.string as NSString
        let new = MarkdownHighlighter.Blocks(in: text)
        var changed = NSRange(location: 0, length: new.length)
        // Without an edit something else was changed, such as the font: colour
        // the whole text again. Another text size changes all of it too.
        if scale == self.scale, let edited, let old = blocks, old.length + growth == new.length, old.isColored == new.isColored {
            changed = [difference(old.math, new.math), difference(old.code, new.code)].compactMap(\.self).reduce(edited, NSUnionRange)
        }
        MarkdownHighlighter.highlight(MarkdownHighlighter.lines(around: changed, in: text), of: storage, blocks: new, scale: scale)
        blocks = new
        self.scale = scale
        edited = nil
        growth = 0
    }

    /// From the first to the last block that the edit changed.
    private func difference(_ old: [NSRange], _ new: [NSRange]) -> NSRange? {
        let old = old.map { NSRange(moved($0.location)..<moved(NSMaxRange($0))) }
        let start = zip(old, new).prefix { $0.0 == $0.1 }.count
        let end = zip(old[start...].reversed(), new[start...].reversed()).prefix { $0.0 == $0.1 }.count
        let changed = old[start..<(old.count - end)] + new[start..<(new.count - end)]
        return changed.first.map { changed.reduce($0, NSUnionRange) }
    }

    /// Where a place in the text before the edit is now.
    private func moved(_ index: Int) -> Int {
        guard let edited, index > edited.location else { return index }
        return max(edited.location, index + growth)
    }
}
