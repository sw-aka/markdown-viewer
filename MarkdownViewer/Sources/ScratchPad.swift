import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The scratch pad's text, saved automatically to Application Support so it
/// survives quitting without ever asking to save.
@Observable
final class ScratchPadStore {
    static let shared = ScratchPadStore(fileURL: .applicationSupportDirectory.appending(path: "Markdown Viewer/Scratch Pad.md"))

    var text: SourceText {
        didSet { scheduleSave() }
    }
    /// Damaged bytes of the file stay as they are, like in a document.
    var format = TextFormat()

    /// Why the text is not on disk, or nil while it is.
    private(set) var saveError: String?
    /// Asks the window to tell the user. Set once, until saving works again.
    var showsSaveError = false

    /// Shows the panel that writes the text to a file of the user's choice.
    var isExporting = false

    /// Where the scratch pad was put that could not be read at launch.
    private(set) var unreadableCopy: URL?
    /// Asks the window to tell the user about it.
    var showsUnreadable = false

    /// Where the text went that was in the file instead of this copy's own. A
    /// second running copy of the app or another program had written it. Kept
    /// until the user has heard about it, at the next launch if need be.
    private(set) var keptCopy: URL? {
        didSet { UserDefaults.standard.set(keptCopy?.path(percentEncoded: false), forKey: Self.keptCopyKey) }
    }
    static let keptCopyKey = "scratchPadKeptCopy"
    /// Asks the window to tell the user about it.
    var showsKeptCopy = false

    /// The window has something to say, and must stay for that.
    var hasMessage: Bool { showsUnreadable || showsKeptCopy }

    let fileURL: URL
    /// The file holds text that could not be read. Nothing may replace it.
    @ObservationIgnored private(set) var isUnread = false
    /// The text that this copy of the app last read from the file or wrote.
    @ObservationIgnored private var savedText: SourceText?
    /// The same as it is in the file. Other bytes there are not from this copy.
    @ObservationIgnored private var savedData: Data?
    /// Not every file system can exchange two files. Set in checks.
    @ObservationIgnored var canExchange = true
    @ObservationIgnored private var toldUser = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private let retryInterval: Duration
    @ObservationIgnored private var unsavedSince: ContinuousClock.Instant?

    init(fileURL: URL, retryInterval: Duration = .seconds(10)) {
        self.fileURL = fileURL
        self.retryInterval = retryInterval
        do {
            // The pad is always written as UTF-8. Only a file that is not needs
            // a guess, which could take text with NUL characters for UTF-16.
            let data = try Data(contentsOf: fileURL)
            if let sound = String(validating: data, as: UTF8.self), !sound.hasPrefix("\u{FEFF}") {
                text = SourceText(sound)
            } else {
                let file = try TextFormat.read(data)
                (text, format) = (SourceText(file.text), file.format)
            }
            savedText = text
            savedData = data
        } catch {
            text = ""
            isUnread = (error as? CocoaError)?.code != .fileReadNoSuchFile
            try? setAsideUnread()
            if !isUnread { (savedText, savedData) = ("", Data()) }
        }
        // Found by the save on quit or before an update.
        if let path = UserDefaults.standard.string(forKey: Self.keptCopyKey), FileManager.default.fileExists(atPath: path) {
            keptCopy = URL(filePath: path)
            showsKeptCopy = true
        }
    }

    /// The user has heard about the kept copy.
    func forgetKeptCopy() { keptCopy = nil }

    func saveAsFile() {
        ComposingTextView.endCompositions()
        // SwiftUI would not show the panel under a sheet, and never again. And
        // a panel would keep the updater from quitting the app.
        guard !SheetGuard.isAsking, !UpdateController.shared.isInstalling else { return }
        guard isExporting else { return isExporting = true }
        // There is no panel, so SwiftUI has lost it, as under the alert that
        // was closing. Only a change of the value brings another one.
        isExporting = false
        Task { isExporting = true }
    }

    /// The next save would replace a file that is there but could not be read.
    /// Until it can be moved away, saving fails, and the user hears about that.
    private func setAsideUnread() throws {
        guard isUnread else { return }
        let kept = fileURL.deletingLastPathComponent().appending(path: "Scratch Pad unreadable \(UUID().uuidString.prefix(8)).md")
        do {
            try FileManager.default.moveItem(at: fileURL, to: kept)
            unreadableCopy = kept
            showsUnreadable = true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // Somebody else took it away.
        }
        isUnread = false
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let since = unsavedSince ?? .now
        unsavedSince = since
        // Every key starts the wait again, but text typed without a pause is on
        // disk after five seconds as well.
        let wait = min(.milliseconds(400), max(.zero, .seconds(5) - since.duration(to: .now)))
        saveTask = Task { [weak self] in
            var delay = wait
            while true {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                if saveNow() {
                    if keptCopy != nil, !SessionRecovery.shared.installationPrepared { showsKeptCopy = true }
                    return
                }
                unsavedSince = nil
                if !toldUser, !SessionRecovery.shared.installationPrepared {
                    toldUser = true
                    showsSaveError = true
                }
                delay = retryInterval
            }
        }
    }

    /// Tries once more, and tells the user again if that fails too.
    func tryAgain() {
        toldUser = false
        scheduleSave()
    }

    /// Returns whether the text is on disk. Never shows anything itself: a
    /// dialog would keep the updater from quitting the app.
    @discardableResult
    func saveNow() -> Bool {
        // A second copy of the app may have written since. One in which nobody
        // typed must not put its old text over that.
        let isUnchanged = savedText == text && FileManager.default.fileExists(atPath: fileURL.path)
        var data = Data()
        do { data = try format.data(for: text.string) } catch {
            // The file's encoding lacks a character. From now on it is UTF-8,
            // and the file as it was is kept.
            if !isUnchanged { (format, savedData) = (TextFormat(), nil) }
            data = Data(text.string.utf8)
        }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try setAsideUnread()
            if !isUnchanged {
                try replaceFile(with: data)
                savedData = data
            }
        } catch {
            // Nothing is at risk if the file already holds this text.
            let saved = try? Data(contentsOf: fileURL)
            guard saved == data || (saved == nil && data.isEmpty) else {
                saveError = error.localizedDescription
                return false
            }
            if !isUnchanged { savedData = data }
        }
        savedText = text
        unsavedSince = nil
        if saveError != nil { saveError = nil }
        if showsSaveError { showsSaveError = false }
        toldUser = false
        return true
    }

    /// Puts the new text in place of the file and looks only then at what was
    /// there. So nothing can be written in between and get lost: the system
    /// exchanges the two files in one step. What this copy did not write itself
    /// stays beside the pad, under a name of its own.
    private func replaceFile(with data: Data) throws {
        // The pad may be a link to a file elsewhere.
        let file = fileURL.resolvingSymlinksInPath(), files = FileManager.default
        if (try? Data(contentsOf: file)) == data { return }
        let other = file.deletingLastPathComponent().appending(path: "Scratch Pad kept \(UUID().uuidString.prefix(8)).md")
        do {
            try data.write(to: other, options: .withoutOverwriting)
            let handle = try FileHandle(forUpdating: other)
            try handle.synchronize()
            try handle.close()
            if let mode = try? files.attributesOfItem(atPath: file.path)[.posixPermissions] {
                try files.setAttributes([.posixPermissions: mode], ofItemAtPath: other.path)
            }
            try exchange(other, file)
        } catch {
            // Still the new text, which the window has as well.
            try? files.removeItem(at: other)
            // The message names the pad, not the file beside it.
            guard let code = (error as? CocoaError)?.code else { throw error }
            throw CocoaError(code, userInfo: [NSFilePathErrorKey: file.path])
        }
        guard files.fileExists(atPath: other.path) else { return }
        let before = try? Data(contentsOf: other)
        if let before, before == savedData || before == data || before.isEmpty { try? files.removeItem(at: other) }
        else { keptCopy = other }
    }

    /// Exchanges two files, or only moves the first one if there is no second.
    private func exchange(_ new: URL, _ file: URL) throws {
        func rename(_ flags: UInt32) -> Int32 { renamex_np(new.path, file.path, flags) == 0 ? 0 : errno }
        func failure(_ number: Int32) -> any Error {
            [EPERM, EACCES, EROFS].contains(number) ? CocoaError(.fileWriteNoPermission) : POSIXError(POSIXErrorCode(rawValue: number) ?? .EIO)
        }
        // Another copy may create or remove the file at the same moment.
        for _ in 0..<100 {
            let result = canExchange ? rename(UInt32(RENAME_SWAP)) : ENOTSUP
            switch result {
            case 0: return
            case ENOENT:
                let moved = rename(UInt32(RENAME_EXCL))
                if moved == 0 { return }
                guard moved == EEXIST else { throw failure(moved) }
            case ENOTSUP, EINVAL:
                return try exchangeInSteps(new, file)
            default: throw failure(result)
            }
        }
        throw POSIXError(.EBUSY)
    }

    /// The same with three moves. None of them replaces a file.
    private func exchangeInSteps(_ new: URL, _ file: URL) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: file.path) else { return try files.moveItem(at: new, to: file) }
        let between = new.deletingPathExtension().appendingPathExtension("old.md")
        try files.moveItem(at: file, to: between)
        do { try files.moveItem(at: new, to: file) } catch {
            try? files.moveItem(at: between, to: file)
            throw error
        }
        try files.moveItem(at: between, to: new)
    }

    /// The text as a file of its own.
    var document: MarkdownDocument {
        var document = MarkdownDocument(text: text)
        if (try? format.data(for: text.string)) != nil { document.format = format }
        return document
    }

    /// Quitting is the last chance to keep text that cannot be saved.
    func confirmQuit() -> Bool {
        while !saveNow() {
            toldUser = true
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "The Scratch Pad could not be saved"
            alert.informativeText = "\(saveError ?? "") If you quit now, you lose everything written since the last successful save."
            alert.addButton(withTitle: "Save as File…")
            alert.addButton(withTitle: "Try Again")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Quit Without Saving").hasDestructiveAction = true
            switch alert.runModal() {
            case .alertFirstButtonReturn: if saveCopy() { return true }
            case .alertSecondButtonReturn: continue
            case .alertThirdButtonReturn: return false
            default: return true
            }
        }
        if let keptCopy {
            let alert = NSAlert()
            alert.messageText = Self.keptCopyTitle
            alert.informativeText = Self.keptCopyMessage(keptCopy)
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Show in Finder")
            if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([keptCopy]) }
            forgetKeptCopy()
        }
        return true
    }

    static let keptCopyTitle = "The Scratch Pad file held other text"
    static func keptCopyMessage(_ copy: URL) -> String {
        "A second copy of Markdown Viewer or another program had changed it. That text was kept as “\(copy.lastPathComponent)”. The Scratch Pad has the text from this window."
    }

    private func saveCopy() -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.markdownText]
        panel.nameFieldStringValue = "Untitled.md"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do {
            let document = document
            try document.format.data(for: text.string).write(to: url, options: .atomic)
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }
}

struct ScratchPadView: View {
    static let windowID = "scratch-pad"

    @State private var store = ScratchPadStore.shared

    var body: some View {
        ContentView(text: $store.text, format: $store.format, baseDirectory: nil, sessionKind: .scratch,
                    saveAsFile: store.saveAsFile)
            .focusedSceneValue(\.canExportScratchPad, !UpdateController.shared.isInstalling)
            // Writes the scratch pad to a file of the user's choice and opens
            // it as a document. The scratch pad itself keeps its text.
            .fileExporter(isPresented: $store.isExporting, document: store.document,
                          contentType: .markdownText, defaultFilename: "Untitled.md") { result in
                switch result {
                case .success(let url):
                    NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
                case .failure(let error):
                    NSAlert(error: error).runModal()
                }
            }
            .alert("The Scratch Pad could not be saved", isPresented: $store.showsSaveError) {
                Button("Save as File…") {
                    ComposingTextView.endCompositions()
                    store.isExporting = true
                }
                Button("Try Again") { store.tryAgain() }
                Button("Continue Writing", role: .cancel) {}
            } message: {
                Text("\(store.saveError ?? "") Your text is still in this window. Markdown Viewer will keep trying to save it.")
            }
            .alert("The Scratch Pad could not be read", isPresented: $store.showsUnreadable, presenting: store.unreadableCopy) { copy in
                Button("OK", role: .cancel) {}
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([copy]) }
            } message: { copy in
                Text("Its file was kept as “\(copy.lastPathComponent)”, and you start with an empty Scratch Pad.")
            }
            .alert(ScratchPadStore.keptCopyTitle, isPresented: $store.showsKeptCopy, presenting: store.keptCopy) { copy in
                Button("OK", role: .cancel) { store.forgetKeptCopy() }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([copy])
                    store.forgetKeptCopy()
                }
            } message: { copy in
                Text(ScratchPadStore.keptCopyMessage(copy))
            }
    }
}

extension FocusedValues {
    /// Set while the scratch pad is the active window.
    @Entry var canExportScratchPad: Bool?
}

/// File > Save (⌘S) in the scratch pad's window. A second menu item with ⌘S does
/// not work: AppKit leaves the key with the one that a document has used.
final class ScratchPadResponder: NSResponder, NSUserInterfaceValidations {
    /// A window does not keep its next responder alive.
    private static let shared = ScratchPadResponder()

    static func attach(to window: NSWindow) {
        guard window.nextResponder !== shared else { return }
        shared.nextResponder = window.nextResponder
        window.nextResponder = shared
    }

    @objc(saveDocument:) func save(_ sender: Any?) { ScratchPadStore.shared.saveAsFile() }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        !UpdateController.shared.isInstalling
    }
}
