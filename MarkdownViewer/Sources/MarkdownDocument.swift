import SwiftUI
import UniformTypeIdentifiers

nonisolated extension UTType {
    static let markdownText = UTType(importedAs: "net.daringfireball.markdown", conformingTo: .plainText)
}

nonisolated extension String {
    /// Compares code by code. `==` also treats differently written accents as
    /// equal, and for that sorts them, which takes minutes for some texts.
    func isSameText(as other: String?) -> Bool {
        guard let other else { return false }
        return (self as NSString).isEqual(to: other)
    }
}

/// The text of a document. SwiftUI compares it with every update of a window,
/// so it brings its own fast `==`. Hold it as this type in views, bindings and
/// observed objects, never as a `String`.
nonisolated struct SourceText: Equatable, ExpressibleByStringLiteral {
    var string: String

    init(_ string: String) { self.string = string }
    init(stringLiteral value: String) { string = value }

    var isEmpty: Bool { string.isEmpty }

    static func == (left: SourceText, right: SourceText) -> Bool { left.string.isSameText(as: right.string) }
}

nonisolated struct MarkdownDocument: FileDocument, Equatable {
    static let readableContentTypes: [UTType] = [.markdownText, .plainText]
    static let writableContentTypes: [UTType] = [.markdownText, .plainText]

    var text: SourceText

    init(text: SourceText = "") {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        text = SourceText(try Self.decode(data))
    }

    /// Strict UTF-8 first, then whatever encoding Foundation detects. Never
    /// replaces bytes with U+FFFD, which would corrupt the file on save.
    /// A leading byte order mark is dropped (GitHub ignores it too).
    static func decode(_ data: Data) throws -> String {
        var string: String
        if let utf8 = String(data: data, encoding: .utf8) {
            string = utf8
        } else {
            var converted: NSString?
            let encoding = NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false], convertedString: &converted, usedLossyConversion: nil)
            guard encoding != 0, let converted else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            string = converted as String
        }
        if string.unicodeScalars.first == "\u{FEFF}" { string.unicodeScalars.removeFirst() }
        return string
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: UpdateWriteProtection.dataForWrite(
            text: text.string, existing: configuration.existingFile?.regularFileContents))
    }
}
