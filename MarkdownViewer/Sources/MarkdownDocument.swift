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
    /// Part of the value, so that undo, reverting and older versions of the
    /// file each bring their own.
    var format = TextFormat()

    init(text: SourceText = "") {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let file = try TextFormat.read(data)
        (text, format) = (SourceText(file.text), file.format)
    }

    /// The text as the editor shows it, without a byte order mark (GitHub
    /// ignores it too).
    static func decode(_ data: Data) throws -> String { try TextFormat.read(data).text }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try UpdateWriteProtection.dataForWrite(
            format.data(for: text.string), existing: configuration.existingFile?.regularFileContents))
    }
}
