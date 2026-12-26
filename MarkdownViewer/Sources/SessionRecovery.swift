import AppKit
import CryptoKit
import SwiftUI
import WebKit

/// A durable snapshot is completed before Sparkle is allowed to terminate.
/// Text is kept in Application Support, never written over the user's files.
final class SessionRecovery {
    static let shared = SessionRecovery()
    final class Entry {
        let id: UUID
        weak var window: NSWindow?
        var kind: SessionWindowKind
        var fileURL: URL?
        var text: Binding<SourceText>
        var format: Binding<TextFormat>?
        var mode: Binding<ViewMode>
        var fraction: Binding<Double>
        init(id: UUID, window: NSWindow, kind: SessionWindowKind, fileURL: URL?, text: Binding<SourceText>, format: Binding<TextFormat>? = nil, mode: Binding<ViewMode>, fraction: Binding<Double>) {
            self.id = id; self.window = window; self.kind = kind; self.fileURL = fileURL
            self.text = text; self.format = format; self.mode = mode; self.fraction = fraction
        }
    }
    private var entries: [UUID: Entry] = [:]
    private var pending: [SavedWindowSession] = []
    /// Text that could not be put back. It waits on disk for the next launch:
    /// a window that opens later may show a file that has changed since.
    private var leftover: [SavedWindowSession] = []
    private var editorRestorations: [ObjectIdentifier: SavedWindowSession] = [:]
    /// By window and not by its address, which a later window can get.
    private let previewRestorations = NSMapTable<NSWindow, NSNumber>.weakToStrongObjects()
    private var editedDocuments: [NSDocument] = []
    /// The windows of the update that is being installed.
    private var prepared: [(id: UUID, document: NSDocument?, saved: SavedWindowSession)] = []
    private var lockedEditors: [NSTextView] = []
    /// Windows whose text is being put back at this moment.
    private var restoring: [UUID: SavedWindowSession] = [:]
    /// Documents that wait for an answer about their files. Meanwhile they stay
    /// on disk, and no window can claim them.
    private var reconciling: [UUID: [SavedWindowSession]] = [:]
    /// Windows that already received their text. SwiftUI registers a window
    /// again on every update, which must not hand it another window's text.
    private var restored: Set<UUID> = []
    /// How long the scroll positions of the previews may take to arrive.
    var previewTimeout = Duration.seconds(1)
    /// How long the disks of the documents may take. After that a file counts as
    /// one that cannot be read, which loses no text.
    var fileTimeout = Duration.seconds(5)
    /// Replaced in checks, which have no disk that does not answer.
    var readFile: @Sendable (URL) -> FileOnDisk? = { FileOnDisk($0) }
    private var startedRestore = false
    private(set) var isRestoring = false
    private(set) var installationPrepared = false
    /// Replaced in checks, which cannot answer a modal alert.
    var presentError: (Error) -> Void = { NSAlert(error: $0).runModal() }
    /// Replaced in checks, which have no document windows.
    var openUntitled: () throws -> Void = {
        _ = try NSDocumentController.shared.openUntitledDocumentAndDisplay(true)
    }
    private init() {
        isRestoring = FileManager.default.fileExists(atPath: recoveryURL.path)
    }

    var recoveryURL: URL {
        URL.applicationSupportDirectory.appending(path: "Markdown Viewer/Update Session.json")
    }

    /// A copy of the last restored snapshot, in case the app crashes before the
    /// text is saved. A normal quit removes it. Every running copy of the app
    /// has its own, named after its process.
    var backupURL: URL { backupURL(of: ProcessInfo.processInfo.processIdentifier) }
    func backupURL(of process: pid_t) -> URL {
        recoveryURL.deletingLastPathComponent().appending(path: "\(Self.backupName) \(process).json")
    }
    private static let backupName = "Last Update Session"

    /// Replaced in checks, which cannot start a second copy of the app.
    var isCopyRunning: (pid_t) -> Bool = { process in
        guard let app = NSRunningApplication(processIdentifier: process), !app.isTerminated else { return false }
        return app.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    /// Backups whose process is gone. One with the number of this process is
    /// from an earlier run, and one without a number from version 0.1.7.
    private var abandonedBackups: [URL] {
        let folder = recoveryURL.deletingLastPathComponent()
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { url in
            guard url.lastPathComponent.hasPrefix(Self.backupName), url.pathExtension == "json" else { return false }
            let number = url.deletingPathExtension().lastPathComponent.dropFirst(Self.backupName.count + 1)
            guard let process = pid_t(number), process != ProcessInfo.processInfo.processIdentifier else { return true }
            return !isCopyRunning(process)
        }
    }

    private func uniqueURL(_ name: String) -> URL {
        let time = Date().formatted(.iso8601.dateSeparator(.dash).timeSeparator(.omitted))
        return recoveryURL.deletingLastPathComponent().appending(path: "\(name) \(time) \(UUID().uuidString.prefix(4)).json")
    }

    func removeBackup() { try? FileManager.default.removeItem(at: backupURL) }

    func register(_ entry: Entry) {
        entries[entry.id] = entry
        if entry.kind == .scratch, let window = entry.window { ScratchPadResponder.attach(to: window) }
        guard isRestoring, !restored.contains(entry.id), let index = pending.firstIndex(where: { saved in
            guard saved.kind == entry.kind, saved.fileURL == entry.fileURL else { return false }
            // macOS opens untitled documents again as well. One with other text
            // is another document.
            let text = entry.text.wrappedValue
            return entry.kind == .scratch || entry.fileURL != nil || text.isEmpty || text.string.isSameText(as: saved.text)
        }) else { return }
        let saved = pending.remove(at: index)
        restored.insert(entry.id)
        restoring[entry.id] = saved
        Task { [weak self] in
            await Task.yield()
            guard let self else { return }
            guard let window = entry.window else {
                // The window closed before its text arrived: keep the text.
                if let saved = restoring.removeValue(forKey: entry.id) { pending.append(saved) }
                keepUnrestored()
                return
            }
            let windowID = ObjectIdentifier(window)
            editorRestorations[windowID] = saved
            previewRestorations.setObject(saved.previewScroll as NSNumber, forKey: window)
            entry.mode.wrappedValue = ViewMode(rawValue: saved.mode) ?? .split
            entry.fraction.wrappedValue = min(0.9, max(0.1, saved.fraction))
            // Setting equal text would still mark the document as edited, and
            // autosave would then rewrite a file nobody changed.
            let text = SourceText(saved.text)
            if entry.text.wrappedValue != text { entry.text.wrappedValue = text }
            // A file has brought its own.
            if entry.fileURL == nil, let format = saved.format, let own = entry.format, own.wrappedValue != format { own.wrappedValue = format }
            window.setFrame(window.constrainFrameRect(saved.frame, to: nil), display: true)
            if saved.minimized { window.miniaturize(nil) }
            else if saved.key { window.makeKeyAndOrderFront(nil) }
            // An unchanged file may not otherwise trigger another renderer pass.
            await Task.yield()
            descendant(NSTextView.self, in: window.contentView).map { restoreEditor(in: $0) }
            descendant(WKWebView.self, in: window.contentView)?.evaluateJavaScript("window.mdv?.rerender()", completionHandler: nil)
            restoring.removeValue(forKey: entry.id)
            keepUnrestored()
            finishRestoringIfPossible()
            // Again when the editor has the size and the mode from above: at
            // another width the same distance from the top shows other text.
            try? await Task.sleep(for: .milliseconds(150))
            descendant(NSTextView.self, in: window.contentView).map { restoreEditor(in: $0) }
            editorRestorations.removeValue(forKey: windowID)
        }
    }

    /// A window's current text and file.
    func entry(_ id: UUID) -> Entry? { entries[id] }
    /// The window that a menu command is for: the one in front, or the one that
    /// the sheet in front belongs to.
    var frontEntry: Entry? {
        let front = [NSApp.keyWindow, NSApp.keyWindow?.sheetParent, NSApp.mainWindow].compactMap(\.self)
        return front.lazy.compactMap { window in self.entries.values.first { $0.window === window } }.first
    }

    var scratchPadHasPanel: Bool {
        entries.values.contains { $0.kind == .scratch && $0.window?.attachedSheet != nil }
    }

    func unregister(_ id: UUID) {
        entries.removeValue(forKey: id)
        restored.remove(id)
    }

    func prepareForInstallation() async throws {
        let order = NSApp.orderedWindows
        let active = entries.values.filter { $0.window != nil }.sorted {
            (order.firstIndex(of: $0.window!) ?? Int.max) > (order.firstIndex(of: $1.window!) ?? Int.max)
        }
        let captured = active.compactMap(\.window)
        // Write protection covers every file, so text that the snapshot lacks
        // could not be saved while the app quits.
        for document in NSDocumentController.shared.documents where document.isDocumentEdited {
            guard document.windowControllers.compactMap(\.window).contains(where: captured.contains) else {
                throw RecoveryError.windowless(document.displayName)
            }
        }
        // Stop native text editing immediately, before anything is awaited.
        // SwiftUI's disabled environment is applied on the next view update.
        ComposingTextView.endCompositions()
        lockedEditors = active.compactMap { descendant(NSTextView.self, in: $0.window?.contentView) }.filter(\.isEditable)
        for editor in lockedEditors { editor.isEditable = false }
        installationPrepared = true
        prepared = active.compactMap { entry in
            snapshot(of: entry).map { (entry.id, entry.window.flatMap(NSDocumentController.shared.document(for:)), $0) }
        }
        // Their windows may still appear while the scroll positions are awaited.
        let waiting = unrestored
        // The scratch pad's text must be in its file or in the snapshot.
        let pad = ScratchPadStore.shared
        let isPadSaved = pad.saveNow()
        let pads = prepared.indices.filter { prepared[$0].saved.kind == .scratch && prepared[$0].saved.text.isSameText(as: pad.text.string) }
        for index in pads { prepared[index].saved.edited = !isPadSaved }
        guard isPadSaved || !pads.isEmpty else { throw RecoveryError.unsavedPad }
        // Failing to save must stop the update, rather than close dirty files.
        try write(prepared.map(\.saved) + waiting)
        // All text is safe from here on, and is no longer written to its files.
        UpdateWriteProtection.setActive(true)
        editedDocuments = NSDocumentController.shared.documents.filter(\.isDocumentEdited)
        for document in editedDocuments { document.updateChangeCount(.changeCleared) }

        // Dates from now: a document without edits can still read its file again.
        let dates = prepared.map { $0.document?.fileModificationDate }
        // A preview or a disk that does not answer must not hold up the update.
        let urls = prepared.compactMap(\.saved.fileURL)
        async let answers = filesOnDisk(urls)
        let scroll = await previewScroll(of: active)
        let files = await answers
        guard installationPrepared else { throw CancellationError() }
        // Those with a composition count as edited only now.
        let late = NSDocumentController.shared.documents.filter { $0.isDocumentEdited && !editedDocuments.contains($0) }
        for document in late { document.updateChangeCount(.changeCleared) }
        editedDocuments += late
        for index in prepared.indices {
            prepared[index].saved.previewScroll = scroll[prepared[index].id] ?? 0
            guard let url = prepared[index].saved.fileURL, let file = files[url] else { continue }
            if prepared[index].document == nil {
                prepared[index].saved.edited = !prepared[index].saved.text.isSameText(as: try? MarkdownDocument.decode(file.data))
            }
            // Someone else changed the file after it was opened: match nothing,
            // so the edited text comes back beside the file and not in its place.
            if let known = dates[index], let modified = file.modified, modified.timeIntervalSince(known) > 1 { continue }
            prepared[index].saved.fileDigest = Data(SHA256.hash(data: file.data))
        }
        try? write(prepared.map(\.saved) + waiting)
    }

    private func snapshot(of entry: Entry) -> SavedWindowSession? {
        guard let window = entry.window else { return nil }
        let editor = descendant(NSTextView.self, in: window.contentView)
        let selection = editor?.selectedRange() ?? NSRange(location: 0, length: 0)
        var saved = SavedWindowSession(
            kind: entry.kind, fileURL: entry.fileURL, text: entry.text.wrappedValue.string,
            mode: entry.mode.wrappedValue.rawValue, fraction: entry.fraction.wrappedValue,
            frame: window.frame, selectionLocation: selection.location, selectionLength: selection.length,
            editorScroll: editor?.enclosingScrollView?.contentView.bounds.origin ?? .zero,
            previewScroll: 0, minimized: window.isMiniaturized, key: window.isKeyWindow)
        saved.knowsEncodings = true
        saved.format = entry.format?.wrappedValue
        guard entry.fileURL != nil else { return saved }
        saved.edited = NSDocumentController.shared.document(for: window)?.isDocumentEdited ?? true
        // Unknown contents match nothing at the next launch.
        saved.fileDigest = Data()
        return saved
    }

    private final class Answers {
        var files: [URL: FileOnDisk] = [:]
        var missing: Set<URL> = []
    }

    /// Reads the files without holding up the app. One that cannot be read, or
    /// not in time, is not in the answer.
    private func filesOnDisk(_ urls: [URL]) async -> [URL: FileOnDisk] {
        let answers = Answers(), read = readFile
        answers.missing = Set(urls)
        for url in answers.missing {
            DispatchQueue.global(qos: .userInitiated).async {
                let file = read(url)
                DispatchQueue.main.async {
                    answers.files[url] = file
                    answers.missing.remove(url)
                }
            }
        }
        let deadline = ContinuousClock.now + fileTimeout
        while !answers.missing.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return answers.files
    }

    private func previewScroll(of entries: [Entry]) async -> [UUID: Double] {
        var positions: [UUID: Double] = [:]
        var missing = 0
        for entry in entries {
            guard let webView = descendant(WKWebView.self, in: entry.window?.contentView) else { continue }
            missing += 1
            webView.evaluateJavaScript("window.scrollY") { value, _ in
                positions[entry.id] = PageValue.number(value, in: PageValue.offsets) ?? 0
                missing -= 1
            }
        }
        let deadline = ContinuousClock.now + previewTimeout
        while missing > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return positions
    }

    func cancelInstallation() {
        UpdateWriteProtection.setActive(false)
        // SwiftUI may not notice that the lock came and went, so undo it here.
        for editor in lockedEditors { editor.isEditable = true }
        lockedEditors = []
        guard installationPrepared else { return }
        let open = NSDocumentController.shared.documents
        for document in editedDocuments where open.contains(document) { document.updateChangeCount(.changeDone) }
        editedDocuments = []
        installationPrepared = false
        let closed = unsavedAndClosed(open: open)
        let known = Set(prepared.map(\.id))
        prepared = []
        let key = UUID()
        if !closed.isEmpty { reconciling[key] = closed }
        // Their text stays on disk until it is back in a window.
        keepUnrestored()
        guard !closed.isEmpty else { return }
        isRestoring = true
        Task {
            var back = await reconciledWithDisk(key, writtenAt: Date())
            // The file was opened again meanwhile: come back beside it.
            let reopened = entries.filter { !known.contains($0.key) }.compactMap(\.value.fileURL)
            for index in back.indices where back[index].fileURL.map(reopened.contains) == true { back[index].fileURL = nil }
            pending = back + pending
            // Only the new windows may take it: the others hold their own text.
            restored.formUnion(entries.keys)
            do {
                try await openWindows(for: back)
                finishRestoringIfPossible()
            } catch { giveUpRestoring(error) }
        }
    }

    /// Windows closed since the snapshot. Nobody was asked to save them, as
    /// their documents did not count as edited while the update was installing.
    private func unsavedAndClosed(open: [NSDocument]) -> [SavedWindowSession] {
        prepared.filter { window in
            guard window.saved.kind == .document, window.saved.edited ?? !window.saved.text.isEmpty else { return false }
            return window.document.map { !open.contains($0) } ?? (entries[window.id] == nil)
        }.map(\.saved)
    }

    private func write(_ windows: [SavedWindowSession]) throws {
        let data = try JSONEncoder().encode(SavedUpdateSession(format: 1, windows: windows))
        try FileManager.default.createDirectory(at: recoveryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: recoveryURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recoveryURL.path)
    }

    /// Documents of an earlier update whose window has not come back yet. The
    /// scratch pad is left out if it is in its own file, which is newer. If not,
    /// it is a document from now on, as newer writing may be in the file by then.
    private var unrestored: [SavedWindowSession] {
        (pending + leftover + restoring.values + reconciling.values.joined()).filter { $0.kind == .document || $0.edited == true }.map { window in
            var window = window
            window.kind = .document
            return window
        }
    }

    /// Text that is back in a window must not be restored again at a later
    /// launch, where it would replace newer writing.
    private func keepUnrestored() {
        // The file now belongs to the update that is being installed.
        guard !installationPrepared else { return }
        if unrestored.isEmpty { try? FileManager.default.removeItem(at: recoveryURL) }
        else { try? write(unrestored) }
    }

    func restoreIfNeeded() async {
        guard !startedRestore else { return }
        startedRestore = true
        // A backup that is still here means that the app did not quit normally
        // after restoring. Keep it, and say so once the windows are back.
        let interrupted = abandonedBackups.compactMap { backup in
            let kept = uniqueURL("Update Session kept")
            return (try? FileManager.default.moveItem(at: backup, to: kept)) == nil ? nil : kept
        }
        await restoreSnapshot()
        guard !interrupted.isEmpty else { return }
        // The alert would hold up the windows that are still getting their text.
        let deadline = ContinuousClock.now + .seconds(2)
        while !restoring.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        for kept in interrupted { presentError(RecoveryError.interrupted(kept)) }
    }

    private func restoreSnapshot() async {
        guard FileManager.default.fileExists(atPath: recoveryURL.path) else { isRestoring = false; return }
        let written = modificationDate(recoveryURL) ?? .distantPast
        let session: SavedUpdateSession
        do {
            session = try JSONDecoder().decode(SavedUpdateSession.self, from: Data(contentsOf: recoveryURL))
            guard session.format == 1 else { throw CocoaError(.fileReadCorruptFile) }
        } catch {
            isRestoring = false
            // Never discard unreadable text, but do not fail at every launch.
            let kept = uniqueURL("Update Session unreadable")
            try? FileManager.default.moveItem(at: recoveryURL, to: kept)
            presentError(RecoveryError.unreadable(kept))
            return
        }
        try? FileManager.default.copyItem(at: recoveryURL, to: backupURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        do {
            // Decide this before any window can claim its text.
            // The scratch pad's first: someone can write in it while a disk is slow.
            let scratch = session.windows.filter { $0.kind == .scratch }.map { reconciledWithDisk($0, writtenAt: written, file: nil) }
            let key = UUID()
            reconciling[key] = session.windows.filter { $0.kind == .document }
            pending = scratch
            isRestoring = true
            let hadScratch = !scratch.isEmpty
            // Existing launch-scene registrations preceded loading the snapshot.
            for entry in Array(entries.values) { register(entry) }
            let documents = await reconciledWithDisk(key, writtenAt: written)
            pending += documents
            for entry in Array(entries.values) { register(entry) }
            try await openWindows(for: scratch + documents)
            if !hadScratch, !ScratchPadStore.shared.hasMessage, !scratchPadHasPanel {
                for entry in entries.values where entry.kind == .scratch { entry.window?.close() }
            }
            finishRestoringIfPossible()
        } catch { giveUpRestoring(error) }
    }

    /// Documents that did not come back stay in the file for a retry.
    private func giveUpRestoring(_ error: Error) {
        isRestoring = false
        leftover += pending
        pending = []
        keepUnrestored()
        presentError(error)
    }

    /// `register` hands each window its text as soon as it appears.
    private func openWindows(for windows: [SavedWindowSession]) async throws {
        for saved in windows where saved.kind == .document {
            if let url = saved.fileURL {
                do {
                    _ = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
                } catch {
                    // Keep all text even if the file cannot be opened.
                    if let index = pending.firstIndex(where: { $0.fileURL == url }) { pending[index].fileURL = nil }
                    try openUntitled()
                }
            } else {
                try openUntitled()
            }
        }
    }

    /// The file may have changed or gone since the snapshot was written. Newer
    /// contents on disk are never replaced: edited text comes back as an
    /// untitled document then, and a file without edits is simply opened.
    func reconciledWithDisk(_ saved: SavedWindowSession, writtenAt written: Date, file onDisk: FileOnDisk?) -> SavedWindowSession {
        if saved.kind == .scratch {
            // The scratch pad saves itself. Version 0.1.6 could leave an old
            // snapshot behind, which must not replace later writing. Nor may the
            // text of a copy that had saved it: another may have written since.
            let store = ScratchPadStore.shared
            var result = saved
            if !store.isUnread, let modified = modificationDate(store.fileURL), saved.edited == false || modified >= written {
                // Text that could not be saved comes back beside newer writing.
                if saved.edited == true, !store.text.string.isSameText(as: saved.text) { result.kind = .document }
                else { (result.text, result.format) = (store.text.string, store.format) }
            }
            return result
        }
        guard saved.kind == .document, saved.fileURL != nil else { return saved }
        var result = saved
        guard let onDisk else {
            result.fileURL = nil
            return result
        }
        let file = try? TextFormat.read(onDisk.data)
        // Older versions read files that are not sound UTF-8 in another way:
        // never put text with their wrong letters over such a file.
        let isMisread = saved.knowsEncodings != true && file.map { $0.format.encoding != .utf8 || $0.format.isDamaged } ?? true
        if saved.fileDigest == nil {
            // From version 0.1.6, which wrote the same bytes again while it
            // quit. Only a clearly later date means that the file changed. It
            // did not say whether its text was edited.
            let changedLater = (onDisk.modified ?? .distantPast).timeIntervalSince(written) > 60
            if isMisread || changedLater, !saved.text.isSameText(as: file?.text) { result.fileURL = nil }
            return result
        }
        guard let text = file?.text, !text.isSameText(as: saved.text) else { return saved }
        // The file wins over text without edits even if it has not changed: the
        // version before the update may have read its encoding differently.
        if saved.edited == false { (result.text, result.format) = (text, file?.format) }
        else if isMisread || saved.fileDigest != Data(SHA256.hash(data: onDisk.data)) { result.fileURL = nil }
        return result
    }

    /// The same for the documents of `reconciling`, whose files are read first.
    private func reconciledWithDisk(_ key: UUID, writtenAt written: Date) async -> [SavedWindowSession] {
        let files = await filesOnDisk((reconciling[key] ?? []).compactMap(\.fileURL))
        return (reconciling.removeValue(forKey: key) ?? []).map { saved in
            reconciledWithDisk(saved, writtenAt: written, file: saved.fileURL.flatMap { files[$0] })
        }
    }

    private func modificationDate(_ url: URL) -> Date? { FileOnDisk.modificationDate(url) }

    private func finishRestoringIfPossible() {
        guard isRestoring, pending.isEmpty, restoring.isEmpty, reconciling.isEmpty else { return }
        isRestoring = false
    }

    func restoreEditor(in editor: NSTextView) {
        guard let window = editor.window, let saved = editorRestorations[ObjectIdentifier(window)],
              editor.string.isSameText(as: saved.text) else { return }
        let count = (editor.string as NSString).length
        let location = min(count, max(0, saved.selectionLocation))
        editor.setSelectedRange(NSRange(location: location, length: min(max(0, saved.selectionLength), count - location)))
        editor.layoutManager?.ensureLayout(for: editor.textContainer!)
        if let scroll = editor.enclosingScrollView {
            scroll.contentView.scroll(to: saved.editorScroll)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func restorePreview(in webView: WKWebView) {
        guard let window = webView.window, let y = previewRestorations.object(forKey: window) else { return }
        previewRestorations.removeObject(forKey: window)
        webView.callAsyncJavaScript("window.scrollTo(0, y)", arguments: ["y": y], in: nil, in: .page, completionHandler: nil)
    }
}

/// A document's file as it is on the disk. Nil if it cannot be read.
nonisolated struct FileOnDisk {
    let data: Data
    let modified: Date?

    init?(_ url: URL) {
        guard let data = try? Data(contentsOf: url) else { return nil }
        self.data = data
        // Afterwards, so that a change meanwhile counts as a later one.
        modified = Self.modificationDate(url)
    }

    static func modificationDate(_ url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}

private enum RecoveryError: LocalizedError {
    case unreadable(URL), interrupted(URL), windowless(String), unsavedPad
    var errorDescription: String? {
        switch self {
        case .unreadable: "The windows from before the update could not be restored."
        case .interrupted: "Markdown Viewer did not quit normally after its last update."
        case .windowless(let name): "“\(name)” has unsaved changes but no window. Quit Markdown Viewer, open it again, and install the update then."
        case .unsavedPad: "The Scratch Pad could not be saved. Open it (⌘0) and save its text as a file."
        }
    }
    var recoverySuggestion: String? {
        switch self {
        case .unreadable(let url): "Their contents were kept in “\(url.path)”."
        case .interrupted(let url): "If text is missing, a copy from before the update was kept in “\(url.path)”."
        case .windowless, .unsavedPad: nil
        }
    }
}

private func descendant<T: NSView>(_ type: T.Type, in root: NSView?) -> T? {
    guard let root else { return nil }
    if let match = root as? T { return match }
    for child in root.subviews {
        if let match = descendant(type, in: child) { return match }
    }
    return nil
}

struct SessionWindowAnchor: NSViewRepresentable {
    let id: UUID
    let kind: SessionWindowKind
    let fileURL: URL?
    @Binding var text: SourceText
    var format: Binding<TextFormat>? = nil
    @Binding var mode: ViewMode
    @Binding var fraction: Double

    final class AnchorView: NSView {
        var attached: ((NSWindow) -> Void)?
        private var closeButton: CloseButtonRelay? { willSet { closeButton?.end() } }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { attached?(window) }
            closeButton = nil // Gives the button back first.
            closeButton = window?.standardWindowButton(.closeButton).map(CloseButtonRelay.init)
        }
    }
    func makeNSView(context: Context) -> AnchorView { AnchorView() }
    func updateNSView(_ view: AnchorView, context: Context) {
        view.attached = { window in
            SessionRecovery.shared.register(.init(id: id, window: window, kind: kind, fileURL: fileURL,
                                                  text: $text, format: format, mode: $mode, fraction: $fraction))
        }
        if let window = view.window { view.attached?(window) }
        context.coordinator.id = id
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var id: UUID? }
    static func dismantleNSView(_ view: AnchorView, coordinator: Coordinator) {
        if let id = coordinator.id { SessionRecovery.shared.unregister(id) }
        view.attached = nil
    }
}
