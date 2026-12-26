import AppKit

enum FeatureTour {
    static let folderName = "MarkdownViewerSamples"

    /// Opens a writable copy of the bundled sample that exercises every
    /// GitHub Markdown feature the preview supports. A copy that is still open
    /// comes to the front instead, with any edits it has.
    static func open() {
        if let document = NSDocumentController.shared.documents.first(where: { isTour($0.fileURL) }) {
            for window in document.windowControllers.compactMap(\.window) {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
            return
        }
        Task {
            do {
                guard let samples = Bundle.main.url(forResource: "Samples", withExtension: nil) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let file = try copy(samples, into: FileManager.default.temporaryDirectory)
                _ = try await NSDocumentController.shared.openDocument(withContentsOf: file, display: true)
            } catch {
                let alert = NSAlert()
                alert.messageText = "The feature tour could not be opened"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    static func isTour(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.lastPathComponent == "Feature Tour.md" && url.pathComponents.contains(folderName)
    }

    /// Every copy gets its own folder, so an earlier one is never replaced.
    static func copy(_ samples: URL, into temporary: URL) throws -> URL {
        let parent = temporary.appending(path: folderName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let folder = parent.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: samples, to: folder)
        return folder.appending(path: "Feature Tour.md")
    }
}

/// The Help menu's pages. The addresses are fixed: they say nothing about the
/// app's version, the Mac or the document.
enum ProjectLinks {
    static let website = URL(string: "https://github.com/sw-aka/markdown-viewer")!
    static let problems = URL(string: "https://github.com/sw-aka/markdown-viewer/issues")!
}
