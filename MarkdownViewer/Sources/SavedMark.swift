import AppKit
import SwiftUI

/// Takes "Edited" away from a window when undo has brought back the text of its
/// file. The document cannot tell: SwiftUI gives it every change of the text as
/// a new one, undo in the editor too.
///
/// Only the file itself counts, never what was read or written some time ago:
/// the bytes that saving would write must be in it, no save may be on its way,
/// and nobody else may have changed the file since the document last saw it.
final class SavedMark {
    private var comparison: Task<Void, Never>?

    /// Compares after the last of several changes, on another thread, so that
    /// typing in a very large file stays quick.
    func textChanged(in window: UUID, format: Binding<TextFormat>) {
        comparison?.cancel()
        comparison = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let document = Self.document(of: window), let url = document.fileURL,
                  let text = SessionRecovery.shared.entry(window)?.text.wrappedValue else { return }
            let written = format.wrappedValue
            guard let version = await Self.version(of: url, ifItHolds: text.string, written) else { return }
            // Waits for a save that is under way, which could replace the file.
            document.performAsynchronousFileAccess { finished in
                MainActor.assumeIsolated {
                    if !Task.isCancelled, Self.document(of: window) === document, document.fileURL == url,
                       FileVersion(url) == version, document.fileModificationDate == version.date,
                       SessionRecovery.shared.entry(window)?.text.wrappedValue == text, format.wrappedValue == written {
                        document.updateChangeCount(.changeCleared)
                    }
                }
                finished()
            }
        }
    }

    /// The document of a window if it counts as edited. An update takes the mark
    /// away and brings it back by itself.
    private static func document(of window: UUID) -> NSDocument? {
        guard !SessionRecovery.shared.installationPrepared, !SessionRecovery.shared.isRestoring,
              let window = SessionRecovery.shared.entry(window)?.window,
              let document = NSDocumentController.shared.document(for: window), document.isDocumentEdited else { return nil }
        return document
    }

    @concurrent private static func version(of url: URL, ifItHolds text: String, _ format: TextFormat) async -> FileVersion? {
        guard let version = FileVersion(url), let data = try? format.data(for: text), data.count == version.size,
              (try? Data(contentsOf: url)) == data else { return nil }
        return version
    }
}

/// What tells one version of a file from another.
private nonisolated struct FileVersion: Equatable {
    let date: Date, size: Int, number: Int

    init?(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attributes[.modificationDate] as? Date, let size = attributes[.size] as? Int,
              let number = attributes[.systemFileNumber] as? Int else { return nil }
        (self.date, self.size, self.number) = (date, size, number)
    }
}
