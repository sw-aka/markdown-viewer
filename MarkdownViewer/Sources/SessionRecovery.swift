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
        var mode: Binding<ViewMode>
        var fraction: Binding<Double>
        init(id: UUID, window: NSWindow, kind: SessionWindowKind, fileURL: URL?, text: Binding<SourceText>, mode: Binding<ViewMode>, fraction: Binding<Double>) {
            self.id = id; self.window = window; self.kind = kind; self.fileURL = fileURL
            self.text = text; self.mode = mode; self.fraction = fraction
        }
    }
    private var entries: [UUID: Entry] = [:]
    private var pending: [SavedWindowSession] = []
    private var editorRestorations: [ObjectIdentifier: SavedWindowSession] = [:]
    private var previewRestorations: [ObjectIdentifier: Double] = [:]
    private var editedDocuments: [NSDocument] = []
    private var lockedEditors: [NSTextView] = []
    /// Windows whose text is being put back at this moment.
    private var restoring: [UUID: SavedWindowSession] = [:]
    /// Windows that already received their text. SwiftUI registers a window
    /// again on every update, which must not hand it another window's text.
    private var restored: Set<UUID> = []
    /// How long the scroll positions of the previews may take to arrive.
    var previewTimeout = Duration.seconds(1)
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
    /// text is saved. A normal quit removes it.
    var backupURL: URL { recoveryURL.deletingLastPathComponent().appending(path: "Last Update Session.json") }

    private func uniqueURL(_ name: String) -> URL {
        let time = Date().formatted(.iso8601.dateSeparator(.dash).timeSeparator(.omitted))
        return recoveryURL.deletingLastPathComponent().appending(path: "\(name) \(time) \(UUID().uuidString.prefix(4)).json")
    }

    func removeBackup() { try? FileManager.default.removeItem(at: backupURL) }

    func register(_ entry: Entry) {
        entries[entry.id] = entry
        guard isRestoring, !restored.contains(entry.id), let index = pending.firstIndex(where: { saved in
            saved.kind == entry.kind && saved.fileURL == entry.fileURL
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
            previewRestorations[windowID] = saved.previewScroll
            entry.mode.wrappedValue = ViewMode(rawValue: saved.mode) ?? .split
            entry.fraction.wrappedValue = min(0.9, max(0.1, saved.fraction))
            // Setting equal text would still mark the document as edited, and
            // autosave would then rewrite a file nobody changed.
            let text = SourceText(saved.text)
            if entry.text.wrappedValue != text { entry.text.wrappedValue = text }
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
        }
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
        lockedEditors = active.compactMap { descendant(NSTextView.self, in: $0.window?.contentView) }.filter(\.isEditable)
        for editor in lockedEditors { editor.isEditable = false }
        installationPrepared = true
        var windows = active.compactMap { entry in snapshot(of: entry).map { (id: entry.id, saved: $0) } }
        // Their windows may still appear while the scroll positions are awaited.
        let waiting = unrestored
        // Failing to save must stop the update, rather than close dirty files.
        try write(windows.map(\.saved) + waiting)
        ScratchPadStore.shared.saveNow()
        // All text is safe from here on, and is no longer written to its files.
        UpdateWriteProtection.setActive(true)
        editedDocuments = NSDocumentController.shared.documents.filter(\.isDocumentEdited)
        for document in editedDocuments { document.updateChangeCount(.changeCleared) }

        // A preview that does not answer must not hold up the update.
        let scroll = await previewScroll(of: active)
        guard installationPrepared else { throw CancellationError() }
        for index in windows.indices { windows[index].saved.previewScroll = scroll[windows[index].id] ?? 0 }
        try? write(windows.map(\.saved) + waiting)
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
        guard let url = entry.fileURL else { return saved }
        let document = NSDocumentController.shared.document(for: window)
        guard let data = try? Data(contentsOf: url) else {
            // Unknown contents: match nothing at the next launch.
            saved.edited = document?.isDocumentEdited ?? true
            saved.fileDigest = Data()
            return saved
        }
        saved.edited = document?.isDocumentEdited ?? !saved.text.isSameText(as: try? MarkdownDocument.decode(data))
        saved.fileDigest = Data(SHA256.hash(data: data))
        // Someone else changed the file after it was opened: match nothing, so
        // the edited text comes back beside the file and not in its place.
        if let known = document?.fileModificationDate,
           let modified = modificationDate(url),
           modified.timeIntervalSince(known) > 1 {
            saved.fileDigest = Data()
        }
        return saved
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
        for document in editedDocuments { document.updateChangeCount(.changeDone) }
        editedDocuments = []
        installationPrepared = false
        keepUnrestored()
    }

    private func write(_ windows: [SavedWindowSession]) throws {
        let data = try JSONEncoder().encode(SavedUpdateSession(format: 1, windows: windows))
        try FileManager.default.createDirectory(at: recoveryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: recoveryURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recoveryURL.path)
    }

    /// Documents of an earlier update whose window has not come back yet. The
    /// scratch pad is left out: it also has its own file, which is newer.
    private var unrestored: [SavedWindowSession] {
        (pending + restoring.values).filter { $0.kind == .document }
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
        var interrupted: URL?
        if FileManager.default.fileExists(atPath: backupURL.path) {
            let kept = uniqueURL("Update Session kept")
            if (try? FileManager.default.moveItem(at: backupURL, to: kept)) != nil { interrupted = kept }
        }
        await restoreSnapshot()
        guard let interrupted else { return }
        // The alert would hold up the windows that are still getting their text.
        let deadline = ContinuousClock.now + .seconds(2)
        while !restoring.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        presentError(RecoveryError.interrupted(interrupted))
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
            let windows = session.windows.map { reconciledWithDisk($0, writtenAt: written) }
            pending = windows
            isRestoring = true
            let hadScratch = windows.contains { $0.kind == .scratch }
            // Existing launch-scene registrations preceded loading the snapshot.
            for entry in Array(entries.values) { register(entry) }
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
            if !hadScratch {
                for entry in entries.values where entry.kind == .scratch { entry.window?.close() }
            }
            finishRestoringIfPossible()
        } catch {
            isRestoring = false
            // Documents that did not come back stay in the file for a retry.
            keepUnrestored()
            presentError(error)
        }
    }

    /// The file may have changed or gone since the snapshot was written. Newer
    /// contents on disk are never replaced: edited text comes back as an
    /// untitled document then, and a file without edits is simply opened.
    func reconciledWithDisk(_ saved: SavedWindowSession, writtenAt written: Date) -> SavedWindowSession {
        if saved.kind == .scratch {
            // The scratch pad saves itself. Version 0.1.6 could leave an old
            // snapshot behind, which must not replace later writing.
            var result = saved
            if let modified = modificationDate(ScratchPadStore.shared.fileURL), modified >= written {
                result.text = ScratchPadStore.shared.text.string
            }
            return result
        }
        guard saved.kind == .document, let url = saved.fileURL else { return saved }
        var result = saved
        guard let data = try? Data(contentsOf: url) else {
            result.fileURL = nil
            return result
        }
        if saved.fileDigest == nil {
            // From version 0.1.6, which wrote the same bytes again while it
            // quit. Only a clearly later date means that the file changed.
            if let modified = modificationDate(url), modified.timeIntervalSince(written) > 60,
               !saved.text.isSameText(as: try? MarkdownDocument.decode(data)) { result.fileURL = nil }
            return result
        }
        guard let digest = saved.fileDigest, digest != Data(SHA256.hash(data: data)),
              let text = try? MarkdownDocument.decode(data), !text.isSameText(as: saved.text) else { return saved }
        if saved.edited == false { result.text = text } else { result.fileURL = nil }
        return result
    }

    private func modificationDate(_ url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    private func finishRestoringIfPossible() {
        guard isRestoring, pending.isEmpty, restoring.isEmpty else { return }
        isRestoring = false
    }

    func restoreEditor(in editor: NSTextView) {
        guard let window = editor.window, let saved = editorRestorations[ObjectIdentifier(window)],
              editor.string.isSameText(as: saved.text) else { return }
        editorRestorations.removeValue(forKey: ObjectIdentifier(window))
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
        guard let window = webView.window, let y = previewRestorations.removeValue(forKey: ObjectIdentifier(window)) else { return }
        webView.callAsyncJavaScript("window.scrollTo(0, y)", arguments: ["y": y], in: nil, in: .page, completionHandler: nil)
    }
}

private enum RecoveryError: LocalizedError {
    case unreadable(URL), interrupted(URL), windowless(String)
    var errorDescription: String? {
        switch self {
        case .unreadable: "The windows from before the update could not be restored."
        case .interrupted: "Markdown Viewer did not quit normally after its last update."
        case .windowless(let name): "“\(name)” has unsaved changes but no window. Quit Markdown Viewer, open it again, and install the update then."
        }
    }
    var recoverySuggestion: String? {
        switch self {
        case .unreadable(let url): "Their contents were kept in “\(url.path)”."
        case .interrupted(let url): "If text is missing, a copy from before the update was kept in “\(url.path)”."
        case .windowless: nil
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
    @Binding var mode: ViewMode
    @Binding var fraction: Double

    final class AnchorView: NSView {
        var attached: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { attached?(window) }
        }
    }
    func makeNSView(context: Context) -> AnchorView { AnchorView() }
    func updateNSView(_ view: AnchorView, context: Context) {
        view.attached = { window in
            SessionRecovery.shared.register(.init(id: id, window: window, kind: kind, fileURL: fileURL,
                                                  text: $text, mode: $mode, fraction: $fraction))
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
