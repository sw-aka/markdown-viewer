import Foundation

/// Links the editor and preview scroll positions by source line.
///
/// Each pane registers a closure that scrolls it to a (fractional) line and
/// reports its own user-driven scrolling. A pane ignores the scroll events it
/// receives right after being scrolled programmatically, which prevents the
/// two panes from chasing each other. Scrolling that only keeps a pane at its
/// line, because its width or its content changed, is not reported at all.
final class ScrollSync {
    var scrollEditor: ((Double) -> Void)?
    var scrollPreview: ((Double) -> Void)?
    /// Whether somebody writes at the end of the text and sees it. The preview
    /// then shows its end too: its last part can be taller than the source.
    var isWritingAtEnd: (() -> Bool)?

    /// Where the reader last scrolled to, in either pane. A pane goes there when
    /// it is shown again.
    private(set) var line: Double?

    private var editorQuietUntil = Date.distantPast
    private var previewQuietUntil = Date.distantPast
    private let quietPeriod: TimeInterval = 0.25

    func editorDidScroll(toLine line: Double) {
        guard Date.now > editorQuietUntil else { return }
        self.line = line
        previewQuietUntil = .now + quietPeriod
        scrollPreview?(line)
    }

    func previewDidScroll(toLine line: Double) {
        guard Date.now > previewQuietUntil else { return }
        self.line = line
        // Laying out a long text may take longer than the quiet period.
        editorQuietUntil = .distantFuture
        scrollEditor?(line)
        editorQuietUntil = .now + quietPeriod
    }
}

/// Where the lines of a text start, in UTF-16 units. Lines end where they do
/// for the preview: at "\n", "\r\n" and a lone "\r", and nowhere else.
nonisolated func sourceLineStarts(of string: NSString) -> [Int] {
    let length = string.length
    let characters = [unichar](unsafeUninitializedCapacity: length) { buffer, count in
        if let start = buffer.baseAddress { string.getCharacters(start, range: NSRange(location: 0, length: length)) }
        count = length
    }
    var starts = [0]
    for index in 0..<length {
        let isEnd = characters[index] == 10 || (characters[index] == 13 && (index + 1 == length || characters[index + 1] != 10))
        if isEnd { starts.append(index + 1) }
    }
    return starts
}

nonisolated extension [Int] {
    /// The line that contains a position, for sorted line starts.
    func lineIndex(at position: Int) -> Int {
        var low = 0, high = count
        while high - low > 1 {
            let middle = (low + high) / 2
            if self[middle] <= position { low = middle } else { high = middle }
        }
        return low
    }
}
