import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// File > Print… and File > Export as PDF… for one window, one at a time.
///
/// Both use WebKit's print operation: it divides the document into pages, keeps
/// the text selectable and follows the paper and margins. `createPDF` would
/// give one endless page with the colours and width of the screen.
final class PaperJob: NSObject {
    enum Kind { case print, pdf }

    /// How many seconds diagrams, maps and pictures may take.
    static let limit = 15.0

    private static var active: [UUID: PaperJob] = [:]

    static func start(_ kind: Kind, session: UUID) {
        guard active[session] == nil, !UpdateController.shared.isInstalling,
              let entry = SessionRecovery.shared.entry(session), let window = entry.window, window.attachedSheet == nil else {
            NSSound.beep()
            return
        }
        // The binding holds every edit up to now, even one not yet rendered.
        let job = PaperJob(kind: kind, text: entry.text.wrappedValue.string, fileURL: entry.fileURL,
                           name: name(kind: entry.kind, fileURL: entry.fileURL), window: window)
        active[session] = job
        Task {
            await job.run()
            active[session] = nil
        }
    }

    /// The suggested file name without its extension, and the title of the PDF.
    static func name(kind: SessionWindowKind, fileURL: URL?) -> String {
        if let fileURL { return fileURL.deletingPathExtension().lastPathComponent }
        return kind == .scratch ? "Scratch Pad" : "Untitled"
    }

    /// Moves a finished file to its place. Replaces a file only if the user
    /// agreed to that, which the save panel asks for files it knew of.
    static func place(_ file: URL, at destination: URL, mayReplace: Bool) throws {
        let path = destination.path(percentEncoded: false)
        let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        if mayReplace, type == .typeRegular {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: file)
        } else if mayReplace, type == .typeSymbolicLink {
            // Only the link. The question did not name the file behind it,
            // which can be any file if someone else made the folder.
            guard rename(file.path(percentEncoded: false), path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            // Fails if anything is there: a file that appeared in the meantime,
            // or a folder, which replacing would delete with its contents.
            try FileManager.default.moveItem(at: file, to: destination)
        }
    }

    private let kind: Kind
    private let text: String
    private let fileURL: URL?
    private let name: String
    private let window: NSWindow
    private(set) var page: PaperPage?
    private var notice: NSAlert?
    private var isCancelled = false
    private var hasClosed = false
    /// Turned off in checks, which have no window on screen.
    var showsProgress = true
    private var finished: CheckedContinuation<Bool, Never>?

    init(kind: Kind, text: String, fileURL: URL?, name: String, window: NSWindow) {
        self.kind = kind; self.text = text; self.fileURL = fileURL; self.name = name; self.window = window
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
    }

    func run() async {
        defer { page?.close() }
        let info = NSPrintInfo.forDocuments()
        switch kind {
        case .print:
            guard let page = await preparedPage(info) else { return }
            let operation = makeOperation(page, info)
            // Paper, orientation and scale are chosen before, in Page Setup: the
            // page is already laid out for them.
            operation.printPanel.options.subtract([.showsPaperSize, .showsOrientation, .showsScaling])
            operation.printPanel.options.insert(.showsPreview)
            // The system reports its own errors, but not this one: it either
            // prints empty pages or, if the panel was still open, nothing.
            let isDone = await run(operation)
            if isDone || operation.printInfo.jobDisposition != .cancel, await !page.isIntact() {
                await tell("Some pages may be empty", "The document needs too much memory to print.")
            }
        case .pdf:
            guard let (destination, exists) = await chooseDestination(), let page = await preparedPage(info) else { return }
            do {
                try await write(page, info, to: destination, mayReplace: exists)
            } catch CocoaError.userCancelled {
                // The user knows.
            } catch {
                await tell("The PDF could not be saved", error.localizedDescription)
            }
        }
    }

    /// The system's save panel, which asks before it lets a file be replaced.
    private func chooseDestination() async -> (URL, exists: Bool)? {
        let panel = NSSavePanel()
        panel.title = "Export as PDF"
        panel.prompt = "Export"
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = name + ".pdf"
        if let fileURL { panel.directoryURL = fileURL.deletingLastPathComponent() }
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return nil }
        return (url, FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    // MARK: Preparing

    /// A page with the whole document, or nil after a failure or a cancel.
    private func preparedPage(_ info: NSPrintInfo) async -> PaperPage? {
        let page = PaperPage(printInfo: info)
        self.page = page
        // Most documents are ready at once and need no message.
        let delayedNotice = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { self?.showNotice() }
        }
        let result = await page.show(text, baseDirectory: fileURL?.deletingLastPathComponent(), limit: Self.limit)
        delayedNotice.cancel()
        hideNotice()
        guard !isCancelled, canShowSheet else { return nil }
        switch result {
        case .complete:
            return page
        case .incomplete:
            let isFine = await tell("Some pictures or diagrams are not ready",
                                    "They took too long to load and may be missing.",
                                    buttons: [kind == .print ? "Print Anyway" : "Export Anyway", "Cancel"])
            return isFine ? page : nil
        case .tooLong:
            await tell("The document is too long", "It would have more than \(PaperPage.mostPages.formatted()) pages.")
            return nil
        case .failed:
            await tell(kind == .print ? "The document could not be printed" : "The PDF could not be made",
                       "The document needs too much memory or time, or its preview did not load.")
            return nil
        }
    }

    @objc private func windowWillClose(_ notification: Notification) { hasClosed = true }

    /// A sheet on a closed window is never answered, and any sheet keeps an
    /// update from quitting the app. The windows of a hidden app and of tabs in
    /// the background are not visible, but still open.
    private var canShowSheet: Bool {
        let isOpen = window.isVisible || window.isMiniaturized || NSApplication.shared.isHidden || (window.tabbedWindows?.count ?? 0) > 1
        return isOpen && !hasClosed && !UpdateController.shared.isInstalling
    }

    private func showNotice() {
        guard notice == nil, !isCancelled, canShowSheet, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = kind == .print ? "Preparing to print…" : "Preparing the PDF…"
        alert.informativeText = "Waiting for diagrams and pictures."
        let progress = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 220, height: 20))
        progress.isIndeterminate = true
        progress.startAnimation(nil)
        alert.accessoryView = progress
        alert.addButton(withTitle: "Cancel")
        notice = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.isCancelled = true
            self?.page?.close()
        }
    }

    private func hideNotice() {
        guard let notice else { return }
        self.notice = nil
        if notice.window.sheetParent != nil { window.endSheet(notice.window, returnCode: .stop) }
    }

    /// Returns whether the user chose the first button.
    @discardableResult
    func tell(_ title: String, _ details: String, buttons: [String] = ["OK"]) async -> Bool {
        guard canShowSheet else { return false }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details
        for button in buttons { alert.addButton(withTitle: button) }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    // MARK: Printing

    private func makeOperation(_ page: PaperPage, _ info: NSPrintInfo) -> NSPrintOperation {
        // The page already has its scale. WebKit would cut it apart at another.
        info.scalingFactor = 1
        let operation = page.webView.printOperation(with: info)
        // WebKit leaves this view without a size, and then prints nothing.
        operation.view?.frame = page.webView.bounds
        operation.jobTitle = name
        return operation
    }

    func write(_ page: PaperPage, _ info: NSPrintInfo, to destination: URL, mayReplace: Bool) async throws {
        // Written elsewhere first: a failure must not cost the user a file.
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination.deletingLastPathComponent(), create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Export.pdf")
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
        let operation = makeOperation(page, info)
        operation.showsPrintPanel = false
        // Long documents take a while. Its sheet also keeps an update waiting.
        operation.showsProgressPanel = showsProgress
        let isDone = await run(operation)
        if !isDone, operation.printInfo.jobDisposition == .cancel { throw CocoaError(.userCancelled) }
        guard isDone, await page.isIntact(), let pdf = CGPDFDocument(file as CFURL), pdf.numberOfPages > 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "Making it was cancelled or failed. No file was changed."])
        }
        try Self.place(file, at: destination, mayReplace: mayReplace)
    }

    /// WebKit answers from its own process, so `run()`, which blocks the main
    /// thread, cannot be used.
    private func run(_ operation: NSPrintOperation) async -> Bool {
        await withCheckedContinuation { continuation in
            finished = continuation
            operation.runModal(for: window, delegate: self,
                               didRun: #selector(printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
        }
    }

    /// AppKit does not promise to call this on the main thread.
    @objc nonisolated private func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        Task { @MainActor in
            finished?.resume(returning: success)
            finished = nil
        }
    }
}

/// File > Export as PDF… and File > Print… (⌘P) for the active window.
struct PaperCommands: Commands {
    /// Only for dimming: SwiftUI can be late, and then this is another window's.
    @FocusedValue(\.printableSession) private var session

    var body: some Commands {
        CommandGroup(after: .importExport) {
            Button("Export as PDF…") { Self.start(.pdf) }
                .disabled(session == nil)
        }
        CommandGroup(replacing: .printItem) {
            // For printing and for the PDF, until the app quits.
            Button("Page Setup…") { NSApp.runPageLayout(nil) }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button("Print…") { Self.start(.print) }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(session == nil)
        }
    }

    static func start(_ kind: PaperJob.Kind) {
        if let window = SessionRecovery.shared.frontEntry { PaperJob.start(kind, session: window.id) }
    }
}

extension FocusedValues {
    /// The active window's document or scratch pad, which can be printed.
    @Entry var printableSession: UUID?
}
