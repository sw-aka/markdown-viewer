import Foundation

/// How a file writes its text down: encoding, byte order mark, line endings and
/// damaged bytes. Saving unchanged text gives the same bytes again, and an edit
/// leaves the bytes of all other text alone, even where the encoding was
/// guessed wrong: wrong letters are then seen, but never written.
nonisolated struct TextFormat: Equatable, Codable {
    private(set) var encoding: String.Encoding {
        get { String.Encoding(rawValue: encodingNumber) }
        set { encodingNumber = newValue.rawValue }
    }
    private var encodingNumber = String.Encoding.utf8.rawValue
    private var mark: [UInt8] = []
    /// UTF-8 with some bytes that are not. Each of them is one private character
    /// in the text, U+10FE80 to U+10FEFF, and the same byte again in the file.
    /// That also holds for such a character pasted from elsewhere.
    private(set) var isDamaged = false
    /// Every line ends with CR LF. New lines of the editor are LF only.
    private(set) var usesCRLF = false
    /// Whether the text can be turned back into the bytes that were read.
    private(set) var isExact = true

    /// UTF-32 comes first: its mark begins with the one of UTF-16.
    private static let marks: [(encoding: String.Encoding, bytes: [UInt8])] = [
        (.utf8, [0xEF, 0xBB, 0xBF]), (.utf32LittleEndian, [0xFF, 0xFE, 0, 0]), (.utf32BigEndian, [0, 0, 0xFE, 0xFF]),
        (.utf16LittleEndian, [0xFF, 0xFE]), (.utf16BigEndian, [0xFE, 0xFF])]

    static func read(_ data: Data) throws -> (text: String, format: TextFormat) {
        var format = TextFormat()
        var text: String?
        var body = data
        if let mark = marks.first(where: { data.starts(with: $0.bytes) }) {
            body = data.dropFirst(mark.bytes.count)
            // Foundation would drop a second mark in UTF-8, see below.
            if mark.encoding != .utf8 { text = String(data: body, encoding: mark.encoding) }
            if text != nil || mark.encoding == .utf8 { (format.encoding, format.mark) = mark }
            else { body = data }
        } else if let encoding = utf16WithoutMark(data) {
            text = String(data: data, encoding: encoding)
            if text != nil { format.encoding = encoding }
        }
        if text == nil { text = String(validating: body, as: UTF8.self) }
        if text == nil {
            text = damagedUTF8(body, isMarked: !format.mark.isEmpty)
            format.isDamaged = text != nil
        }
        if text == nil {
            format.mark = []
            (text, format.encoding) = try guess(data)
        }
        guard var text else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        format.usesCRLF = text.withUTF8(hasOnlyCRLF)
        format.isExact = (try? format.data(for: text)) == data
        return (text, format)
    }

    func data(for text: String) throws -> Data {
        guard isExact else { throw TextFormatError.inexact }
        var text = text
        let bytes = text.withUTF8(fileBytes)
        if encoding == .utf8 { return Data(mark) + bytes }
        let whole = String(decoding: bytes, as: UTF8.self)
        // UTF-16 and UTF-32 have every character.
        if Self.marks.contains(where: { $0.encoding == encoding }), let body = whole.data(using: encoding) { return Data(mark) + body }
        // Some Japanese encodings lack two ASCII characters.
        let missing = Set(text.unicodeScalars.lazy.filter { !$0.isASCII || $0 == "\\" || $0 == "~" }).filter { !keeps($0) }
        // Some codes stand for two characters that have none alone, such as "か゚".
        guard let body = convert(whole),
              missing.isEmpty || String(data: body, encoding: encoding)?.unicodeScalars.elementsEqual(whole.unicodeScalars) == true else {
            throw TextFormatError.missing(missing.sorted().prefix(5).map(Self.name).joined(separator: " "), encoding)
        }
        return Data(mark) + body
    }

    /// Nil if a character does not fit. `data(using:)` stops the app for some,
    /// such as U+1160 in Korean.
    private func convert(_ text: String) -> Data? {
        CFStringCreateExternalRepresentation(nil, text as CFString, CFStringConvertNSStringEncodingToEncoding(encoding.rawValue), 0) as Data?
    }

    /// Some encodings drop a character that they lack, or write "oe" for "œ".
    /// The same sign in another width or shape is fine, input methods need it
    /// ("〜" in Japanese), but never another ideograph.
    private func keeps(_ scalar: Unicode.Scalar) -> Bool {
        // After a space, because U+FEFF alone is a byte order mark.
        guard let data = convert(" \(scalar)"), let back = String(data: data, encoding: encoding)?.unicodeScalars else { return false }
        return scalar.isASCII || scalar.properties.isIdeographic ? back.contains(scalar) : back.contains { !$0.isASCII }
    }

    /// The character, or its number if it cannot be seen.
    private static func name(_ scalar: Unicode.Scalar) -> String {
        guard scalar.properties.isDefaultIgnorableCodePoint || scalar.properties.isWhitespace else { return String(scalar) }
        let number = String(scalar.value, radix: 16, uppercase: true)
        return "U+" + String(repeating: "0", count: max(0, 4 - number.count)) + number
    }

    private func fileBytes(_ text: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        guard isDamaged || usesCRLF else { return Array(text) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.count)
        var index = 0
        while index < text.count {
            let byte = text[index]
            if isDamaged, byte == 0xF4, text[index + 1] == 0x8F, text[index + 2] & 0xFE == 0xBA {
                bytes.append(text[index + 3] | (text[index + 2] & 1) << 6)
                index += 4
                continue
            }
            if usesCRLF, byte == 0x0A, index == 0 || text[index - 1] != 0x0D { bytes.append(0x0D) }
            bytes.append(byte)
            index += 1
        }
        return bytes
    }

    private static func hasOnlyCRLF(_ text: UnsafeBufferPointer<UInt8>) -> Bool {
        var previous: UInt8 = 0
        var found = false
        for byte in text {
            if byte == 0x0A {
                guard previous == 0x0D else { return false }
                found = true
            }
            previous = byte
        }
        return found
    }

    /// Such a file is often valid UTF-8 with NUL characters, but text typed
    /// into it would break it. NUL is then half of many characters, and always
    /// the same half.
    private static func utf16WithoutMark(_ data: Data) -> String.Encoding? {
        guard data.count.isMultiple(of: 2) else { return nil }
        var zeros = (even: 0, odd: 0)
        data.withUnsafeBytes { bytes in
            for index in bytes.indices where bytes[index] == 0 {
                if index.isMultiple(of: 2) { zeros.even += 1 } else { zeros.odd += 1 }
            }
        }
        let (more, fewer) = (max(zeros.even, zeros.odd), min(zeros.even, zeros.odd))
        guard more > 0, more >= data.count / 20, fewer <= more / 10 else { return nil }
        // Sound UTF-8 can hold a few NUL characters. In UTF-16 one half of most
        // characters is a small number, NUL for ASCII and others for many
        // alphabets.
        let half = zeros.odd > zeros.even ? 1 : 0
        let low = data.enumerated().count { $0.offset % 2 == half && $0.element < 0x20 }
        if 5 * low < 2 * data.count, String(validating: data, as: UTF8.self) != nil { return nil }
        return zeros.odd > zeros.even ? .utf16LittleEndian : .utf16BigEndian
    }

    /// Nil when a fifth or more of the bytes above ASCII are wrong: without a
    /// byte order mark it is another encoding then. Pairs like "ß“" in
    /// Windows-1252 look like UTF-8, so a small majority proves nothing.
    private static func damagedUTF8(_ data: Data, isMarked: Bool) -> String? {
        var text: [UInt8] = []
        text.reserveCapacity(data.count)
        var right = 0, wrong = 0
        data.withUnsafeBytes { bytes in
            var parser = Unicode.UTF8.ForwardParser()
            var iterator = bytes.makeIterator()
            // Everything from sound to index is copied in one piece.
            var sound = 0, index = 0
            func keep(_ count: Int) {
                text.append(contentsOf: bytes[sound..<index])
                for byte in bytes[index..<index + count] {
                    text.append(0xF4)
                    text.append(0x8F)
                    text.append(byte < 0xC0 ? 0xBA : 0xBB)
                    text.append(0x80 | byte & 0x3F)
                }
                index += count
                sound = index
            }
            while true {
                switch parser.parseScalar(from: &iterator) {
                case .emptyInput:
                    text.append(contentsOf: bytes[sound...])
                    return
                case .error(let count):
                    wrong += count
                    keep(count)
                case .valid(let scalar):
                    if scalar.count > 1 { right += scalar.count }
                    // The private characters themselves, if the file has any.
                    if scalar.count == 4, bytes[index] == 0xF4, bytes[index + 1] == 0x8F, bytes[index + 2] & 0xFE == 0xBA { keep(4) }
                    else { index += scalar.count }
                }
            }
        }
        return isMarked || right > 4 * wrong ? String(decoding: text, as: UTF8.self) : nil
    }

    private static func guess(_ data: Data) throws -> (String, String.Encoding) {
        func detect(_ data: Data) -> (String, String.Encoding)? {
            var text: NSString?
            let encoding = NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false], convertedString: &text, usedLossyConversion: nil)
            guard encoding != 0, let text else { return nil }
            return (text as String, String.Encoding(rawValue: encoding))
        }
        // This takes half a second for each megabyte: a part will do.
        if data.count > 200_000, let first = data.firstIndex(where: { $0 >= 0x80 }) {
            let part = data[max(data.startIndex, first - 1000)...].prefix(100_000)
            if let (_, encoding) = detect(Data(part[...(part.lastIndex(of: 0x0A).flatMap { $0 > first ? $0 : nil } ?? part.endIndex - 1)])),
               let text = String(data: data, encoding: encoding) { return (text, encoding) }
        }
        guard let found = detect(data) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return found
    }
}

/// Saving would change text that nobody edited, so the file stays as it is.
nonisolated enum TextFormatError: LocalizedError {
    case missing(String, String.Encoding), inexact

    var errorDescription: String? {
        switch self {
        case .missing(let characters, let encoding):
            "The encoding of this file, \(String.localizedName(of: encoding)), has no “\(characters)”."
        case .inexact: "This file cannot be saved without changing other parts of its text."
        }
    }
    /// NSDocument puts its own sentence in place of the description and shows
    /// only the reason with it.
    var failureReason: String? { errorDescription }
    var recoverySuggestion: String? {
        let copy = "copy all text into a new document, which is saved as UTF-8."
        return switch self {
        case .missing: "Remove it, or " + copy
        case .inexact: "To keep your changes, " + copy
        }
    }
}
