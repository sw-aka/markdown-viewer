import Foundation
import CoreGraphics

nonisolated enum SessionWindowKind: String, Codable { case scratch, document }

nonisolated struct SavedWindowSession: Codable {
    var kind: SessionWindowKind
    var fileURL: URL?
    var text: String
    var mode: String
    var fraction: Double
    var frame: CGRect
    var selectionLocation: Int
    var selectionLength: Int
    var editorScroll: CGPoint
    var previewScroll: Double
    var minimized: Bool
    var key: Bool
    /// Missing in snapshots written before version 0.1.7. For the scratch pad:
    /// false if its own file had this text, true if it could not be saved.
    var edited: Bool? = nil
    /// SHA-256 of the file on disk that this text belongs to.
    var fileDigest: Data? = nil
    /// Missing in snapshots of versions that knew only sound UTF-8 and could
    /// read other files with wrong letters.
    var knowsEncodings: Bool? = nil
    /// How the text is written to a file. Missing before version 0.1.8.
    var format: TextFormat? = nil
}

nonisolated struct SavedUpdateSession: Codable {
    let format: Int
    let windows: [SavedWindowSession]
}
