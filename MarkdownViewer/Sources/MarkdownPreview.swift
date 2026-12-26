import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// GitHub-style rendered preview. The page and its renderer are bundled in
/// Resources/Renderer and served over the custom `mdv:` scheme:
/// - `mdv://app/<path>` serves bundled renderer files.
/// - `mdv://doc/<absolute path>` serves local files referenced by the document
///   (relative images and links are rewritten to this form by the renderer).
struct MarkdownPreview: NSViewRepresentable {
    let markdown: SourceText
    let baseDirectory: URL?
    let scrollSync: ScrollSync
    let syncEnabled: Bool
    var textScale = 1.0
    /// False while the preview is collapsed (Source mode): it then gives up focus.
    var isActive = true
    /// True in Preview-only mode: the page takes focus when shown.
    var takesFocus = false
    var finder: PreviewFinder?
    var watch: PreviewWatch?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(context.coordinator.files, forURLScheme: LocalSchemeHandler.scheme)
        configuration.userContentController.add(WeakMessageHandler(context.coordinator), name: "mdv")
        configuration.preferences.isElementFullscreenEnabled = false

        // Tab reaches links, copy buttons and diagram controls.
        configuration.preferences.tabFocusesLinks = true

        let webView = PreviewWebView(frame: .zero, configuration: configuration)
        webView.isReachable = isActive
        webView.pageZoom = TextSize.clamped(textScale)
        webView.finder = finder
        finder?.webView = webView
        webView.navigationDelegate = context.coordinator
        webView.isInspectable = true
        webView.allowsMagnification = true
        webView.setValue(false, forKey: "drawsBackground")
        webView.setAccessibilityIdentifier("MarkdownPreview")
        context.coordinator.webView = webView

        scrollSync.scrollPreview = { [weak coordinator = context.coordinator] line in
            coordinator?.scroll(toLine: line)
        }

        webView.load(URLRequest(url: LocalSchemeHandler.page))
        if let watch { context.coordinator.start(watch, markdown: markdown.string, baseDirectory: baseDirectory) }
        context.coordinator.update(markdown: markdown.string, baseDirectory: baseDirectory)
        return webView
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.end()
        webView.navigationDelegate = nil
        webView.endProcess()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        (webView as? PreviewWebView)?.isReachable = isActive
        let zoom = TextSize.clamped(textScale)
        if webView.pageZoom != zoom { webView.pageZoom = zoom }
        if !isActive {
            DispatchQueue.main.async { [weak webView] in
                guard let webView, let window = webView.window,
                      let responder = window.firstResponder as? NSView, responder.isDescendant(of: webView) else { return }
                window.makeFirstResponder(nil)
            }
        } else if takesFocus, !context.coordinator.hadFocusRequest {
            DispatchQueue.main.async { [weak webView] in
                guard let webView else { return }
                webView.window?.makeFirstResponder(webView)
            }
        }
        context.coordinator.hadFocusRequest = takesFocus
        context.coordinator.update(markdown: markdown.string, baseDirectory: baseDirectory)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: MarkdownPreview {
            didSet {
                // The page was hidden: it goes to where the reader is in the editor.
                if parent.isActive, !oldValue.isActive, let line = parent.scrollSync.line { move(toLine: line) }
            }
        }
        weak var webView: WKWebView?
        let files = LocalSchemeHandler()
        var hadFocusRequest = false

        private var isReady = false
        private var renderedMarkdown: String?
        private var renderedBase: URL?
        private var pendingMarkdown: String?
        private var pendingBase: URL?
        private var debounce: Task<Void, Never>?
        /// The newest line from the page that the editor has not moved to yet.
        private var reportedLine: Double?
        private var crashes = CrashLimit()
        /// The current text keeps crashing the page: a notice is shown instead.
        private var isStopped = false
        /// The page's process ended even with the notice. An edit starts it again.
        private var isGone = false
        /// The page gets one text at a time. While it is busy only the newest
        /// one waits, not one for every key.
        private var isRendering = false
        private var renderNumber = 0
        /// The page starts at its top after a crash, the reader was elsewhere.
        private var returnsToLine = false

        init(_ parent: MarkdownPreview) {
            self.parent = parent
            super.init()
            // Pictures are changed in other apps.
            NotificationCenter.default.addObserver(self, selector: #selector(showChangedFiles), name: NSApplication.didBecomeActiveNotification, object: nil)
        }

        /// Asks the page again and again whether it still answers.
        private var watching: Task<Void, Never>?
        /// The web view is gone, or another one has taken over.
        private var hasEnded = false

        func end() {
            hasEnded = true
            watching?.cancel()
        }

        /// Sleep of the Mac does not count.
        private var asked: SuspendingClock.Instant?


        func start(_ watch: PreviewWatch, markdown: String, baseDirectory: URL?) {
            if watch.number > 0 { returnsToLine = true }
            if watch.isStopped {
                isStopped = true
                renderedMarkdown = markdown
                renderedBase = baseDirectory
            }
            watching = Task { [weak self, weak watch] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3), tolerance: .seconds(1))
                    guard !Task.isCancelled, let self, let watch else { return }
                    ask(watch)
                }
            }
        }

        private func ask(_ watch: PreviewWatch) {
            if let asked {
                if asked.duration(to: .now) >= PreviewWatch.patience { watch.isSlow = true }
                return
            }
            guard isReady, let webView else { return }
            asked = .now
            // Also called when the page's process ends.
            webView.evaluateJavaScript("0") { [weak self, weak watch] _, _ in
                guard let self, !hasEnded else { return }
                asked = nil
                watch?.isSlow = false
            }
        }

        @objc private func showChangedFiles() {
            files.lookForChanges { [weak self] in
                guard let self, !isStopped else { return }
                if pendingMarkdown == nil {
                    pendingMarkdown = renderedMarkdown
                    pendingBase = renderedBase
                }
                flush()
            }
        }

        func update(markdown: String, baseDirectory: URL?) {
            // Compare with the newest requested text, not just the rendered one,
            // so typing and undoing within the debounce still renders the latest.
            let latest = pendingMarkdown ?? renderedMarkdown
            let latestBase = pendingMarkdown != nil ? pendingBase : renderedBase
            guard !markdown.isSameText(as: latest) || baseDirectory != latestBase else { return }
            pendingMarkdown = markdown
            pendingBase = baseDirectory
            if isGone, let webView {
                isGone = false
                load(webView)
            }
            guard isReady else { return }
            // Render the first change immediately, then coalesce rapid typing.
            debounce?.cancel()
            let delay: Duration = renderedMarkdown == nil ? .zero : .milliseconds(90)
            debounce = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.flush()
            }
        }

        private func flush() {
            guard !hasEnded, isReady, !isRendering, webView != nil, let markdown = pendingMarkdown else { return }
            let base = pendingBase
            renderedMarkdown = markdown
            renderedBase = base
            pendingMarkdown = nil
            isStopped = false
            if parent.watch?.isStopped == true { parent.watch?.isStopped = false }
            render(markdown, base: base)
        }

        private func render(_ markdown: String, base: URL?) {
            renderNumber += 1
            let number = renderNumber
            isRendering = true
            Task { [weak self] in
                var options = await LocalSchemeHandler.folderOptions(for: base)
                guard let self, number == renderNumber else { return }
                options["versions"] = files.versions
                options["showsEnd"] = showsEnd
                webView?.callAsyncJavaScript(
                    // Without "return", so this does not wait for the diagrams.
                    "window.mdv.render(markdown, options)",
                    arguments: ["markdown": markdown, "options": options],
                    in: nil,
                    in: .page
                ) { [weak self] _ in
                    // Also called when the page's process ends.
                    guard let self, number == renderNumber else { return }
                    isRendering = false
                    flush()
                }
            }
        }

        func scroll(toLine line: Double) {
            if parent.syncEnabled { move(toLine: line) }
        }

        private var showsEnd: Bool { parent.syncEnabled && parent.scrollSync.isWritingAtEnd?() == true }

        private func move(toLine line: Double) {
            guard isReady else { return }
            webView?.callAsyncJavaScript("window.mdv.scrollToLine(line, showsEnd)", arguments: ["line": line, "showsEnd": showsEnd], in: nil, in: .page, completionHandler: nil)
        }

        // MARK: Messages from the page

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            switch type {
            case "ready":
                isReady = true
                isRendering = false
                if pendingMarkdown == nil, isStopped {
                    render("> [!WARNING]\n> The preview stopped because this document needs too much memory or time. Edit it to try again.", base: nil)
                    return
                }
                if pendingMarkdown == nil, let renderedMarkdown {
                    // The page reloaded (e.g. web content process restart): render again.
                    pendingMarkdown = renderedMarkdown
                    pendingBase = renderedBase
                }
                renderedMarkdown = nil
                flush()
            case "rendered":
                parent.finder?.pageDidRender()
                if let webView { SessionRecovery.shared.restorePreview(in: webView) }
                if returnsToLine, !isStopped {
                    returnsToLine = false
                    if let line = parent.scrollSync.line { move(toLine: line) }
                }
            case "scroll":
                // Only a visible page is scrolled by the reader.
                guard parent.isActive, let line = PageValue.number(body["line"], in: PageValue.lines) else { break }
                let isScheduled = reportedLine != nil
                reportedLine = line
                guard !isScheduled else { break }
                // Finding a line takes long in a large text. Messages that
                // arrive meanwhile move the editor once, not once each.
                DispatchQueue.main.async { [weak self] in
                    guard let self, let line = reportedLine else { return }
                    reportedLine = nil
                    if parent.isActive { parent.scrollSync.previewDidScroll(toLine: line) }
                }
            case "copy":
                if let text = body["text"] as? String {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            case "open":
                if let string = body["url"] as? String, let url = URL(string: string) { open(url) }
            default:
                break
            }
        }

        private func open(_ url: URL) {
            guard url.absoluteString.utf8.count <= PageValue.longestURL else { return }
            if let fileURL = LocalSchemeHandler.fileURL(for: url) {
                openLocalFile(fileURL)
            } else if ["http", "https", "mailto", "tel"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
        }

        /// Opens Markdown in this app and harmless documents in their default
        /// app. Decides on the resolved file's real type (symlinks followed), so
        /// a link can never launch an app or script; anything else is revealed
        /// in Finder.
        private func openLocalFile(_ fileURL: URL) {
            // Not on the main thread: the file can be on a disk that does not answer.
            DispatchQueue.global(qos: .userInitiated).async {
                let resolved = fileURL.resolvingSymlinksInPath()
                let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .isPackageKey, .contentTypeKey, .fileSizeKey])
                DispatchQueue.main.async { Self.openLocalFile(fileURL, resolved: resolved, values: values) }
            }
        }

        private static func openLocalFile(_ fileURL: URL, resolved: URL, values: URLResourceValues?) {
            guard let values, values.isRegularFile == true, values.isPackage != true, let type = values.contentType else {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                return
            }
            let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn"]
            // Opened in their default app only when both the extension and the
            // real content type agree (images, PDF, plain text, common media).
            let openableExtensions: Set<String> = [
                "png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff", "bmp",
                "pdf", "txt", "mp4", "mov", "m4v", "mp3", "m4a", "wav", "aiff",
            ]
            let openableTypes: [UTType] = [.image, .pdf, .plainText, .audiovisualContent]
            let ext = resolved.pathExtension.lowercased()
            if markdownExtensions.contains(ext), (values.fileSize ?? 0) <= LocalSchemeHandler.largestFile {
                NSDocumentController.shared.openDocument(withContentsOf: fileURL, display: true) { _, _, _ in }
            } else if openableExtensions.contains(ext), openableTypes.contains(where: type.conforms(to:)),
                      ![.script, .executable, .application, .bundle, .package, .svg, .html].contains(where: type.conforms(to:)) {
                // Use the type's default app explicitly: a plain open() would
                // honour a per-file "Open With" override stored in the file.
                if let app = NSWorkspace.shared.urlForApplication(toOpen: type) {
                    NSWorkspace.shared.open([resolved], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            }
        }

        // MARK: Navigation

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            // Only the renderer page itself may load in the main frame (initial
            // load and reloads), never as the result of a click in the document.
            if action.navigationType != .linkActivated, action.targetFrame?.isMainFrame == true,
               url.scheme == LocalSchemeHandler.scheme, url.host == "app", url.path == "/index.html" {
                return .allow
            }
            if action.navigationType == .linkActivated { open(url) }
            return .cancel
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            isReady = false
            returnsToLine = true
            // Showing a document that crashes the page every time would never end.
            if crashes.isExceeded(byCrashAt: .now) {
                if isStopped, pendingMarkdown == nil {
                    isGone = true
                    return
                }
                isStopped = true
                parent.watch?.isStopped = true
            }
            load(webView)
        }

        private func load(_ webView: WKWebView) {
            // Not reload(): that does nothing if the page has never appeared.
            webView.load(URLRequest(url: LocalSchemeHandler.page))
        }
    }
}

extension WKWebView {
    /// For a web view that is not needed any more. Without this the process of
    /// a page that hangs goes on. WebKit has no public way for it.
    func endProcess() {
        let end = Selector(("_killWebContentProcessAndResetState"))
        if responds(to: end) { perform(end) }
    }
}

/// Gives the find commands to the preview's own bar. WebKit has none on macOS.
final class PreviewWebView: WKWebView {
    weak var finder: PreviewFinder?

    /// False while the pane is collapsed: it then leaves the Tab order. Hiding
    /// the view instead would make WebKit stop drawing diagrams.
    var isReachable = true
    override var canBecomeKeyView: Bool { isReachable && super.canBecomeKeyView }

    private var hasFocus: Bool {
        (window?.firstResponder as? NSView)?.isDescendant(of: self) == true
    }

    /// The key window asks all its views before the menu bar, so this also works
    /// while the search field, a toolbar button or nothing has the focus.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, let finder, finder.accepts(pageHasFocus: hasFocus),
           // The same letter as in the menu bar on every keyboard layout.
           let key = event.characters(byApplyingModifiers: .command),
           let command = PreviewFinder.command(key: key, modifiers: event.modifierFlags) {
            finder.perform(command)
            return true
        }
        // WebKit would ask the page first. The page has no use for these keys,
        // and one that hangs would keep the menu bar from getting them.
        let isTab = event.keyCode == 48 // With Control: the next tab.
        if event.modifierFlags.contains(.command) || isTab && event.modifierFlags.contains(.control) { return false }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let finder, finder.isShown { finder.close() } else { super.keyDown(with: event) }
    }

    // Edit > Find, chosen with the pointer while the page has the focus.

    private func command(of item: NSValidatedUserInterfaceItem) -> PreviewFinder.Command? {
        switch NSTextFinder.Action(rawValue: item.tag) {
        case .showFindInterface: .open
        case .nextMatch: .next
        case .previousMatch: .previous
        default: nil
        }
    }

    override func performTextFinderAction(_ sender: Any?) {
        guard let item = sender as? NSValidatedUserInterfaceItem, let command = command(of: item) else { return }
        finder?.perform(command)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard item.action == #selector(performTextFinderAction(_:)) else { return super.validateUserInterfaceItem(item) }
        return finder != nil && command(of: item) != nil
    }
}

/// Three crashes of the page within ten minutes are too many. A document can
/// need a while each time.
struct CrashLimit {
    private var times: [Date] = []

    mutating func isExceeded(byCrashAt now: Date) -> Bool {
        times = times.filter { now.timeIntervalSince($0) < 600 } + [now]
        return times.count >= 3
    }
}

/// Checks values that come from the page. The document can influence them, so a
/// number may be infinite, not a number, or far outside any sensible range, and
/// converting such a number to an integer would stop the app.
enum PageValue {
    static let lines = 0.0...1e9
    static let offsets = 0.0...1e9
    static let longestURL = 65_536

    static func number(_ value: Any?, in range: ClosedRange<Double>) -> Double? {
        // Comparisons with NaN are false, so the range refuses it as well.
        guard let number = value as? Double, range.contains(number) else { return nil }
        return number
    }
}

/// Breaks the retain cycle between WKUserContentController and the coordinator.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

/// Serves bundled renderer files and local document assets over `mdv:`.
final class LocalSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "mdv"
    static let page = URL(string: "mdv://app/index.html")!

    static func documentURL(for fileURL: URL, isDirectory: Bool) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "doc"
        components.path = fileURL.path(percentEncoded: false)
        // Exactly one slash at the end: "../a.png" would otherwise only remove
        // the empty part between two of them.
        if isDirectory, !components.path.hasSuffix("/") { components.path += "/" }
        return components.url!
    }

    /// Where the page finds the files a document names: relative ones, and ones
    /// from "/", which on GitHub is the top folder of the repository.
    static func folderOptions(for base: URL?) async -> [String: Any] {
        guard let base else { return [:] }
        // Looked up again now and then: "git init" can come later.
        if folders[base].map({ $0.time.duration(to: .now) > .seconds(10) }) ?? true { search(base) }
        // A disk that does not answer must not hold up the text for long.
        let deadline = ContinuousClock.now + searchLimit
        while folders[base] == nil, ContinuousClock.now < deadline {
            guard (try? await Task.sleep(for: .milliseconds(5))) != nil else { break }
        }
        // The next change of the text need not wait again.
        if folders[base] == nil { folders[base] = (nil, .now) }
        var options = ["baseURL": documentURL(for: base, isDirectory: true).absoluteString]
        if let root = folders[base]?.root { options["rootURL"] = documentURL(for: root, isDirectory: true).absoluteString }
        return options
    }

    private static var folders: [URL: (root: URL?, time: ContinuousClock.Instant)] = [:]
    private static var searching: Set<URL> = []
    static let searchLimit = Duration.seconds(1)
    /// Replaced in checks, which have no disk that does not answer.
    static var findRepository: @Sendable (URL) -> URL? = { LocalSchemeHandler.repositoryFolder(of: $0) }

    private static func search(_ base: URL) {
        guard searching.insert(base).inserted else { return }
        let find = findRepository
        DispatchQueue.global(qos: .userInitiated).async {
            let root = find(base)
            DispatchQueue.main.async {
                searching.remove(base)
                folders[base] = (root, .now)
            }
        }
    }

    nonisolated private static func repositoryFolder(of folder: URL) -> URL? {
        var folder = folder.standardizedFileURL
        while folder.pathComponents.count > 1 {
            // A file in worktrees and submodules.
            if FileManager.default.fileExists(atPath: folder.appending(path: ".git").path(percentEncoded: false)) { return folder }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    static func fileURL(for url: URL) -> URL? {
        guard url.scheme == scheme, url.host == "doc" else { return nil }
        // Empty if the encoded name is not UTF-8. That would be the current folder.
        let path = url.path(percentEncoded: false)
        return path.isEmpty ? nil : URL(filePath: path)
    }

    private static let rendererRoot = Bundle.main.resourceURL!.appending(path: "Renderer", directoryHint: .isDirectory)

    /// The largest local file a document can show. GitHub's limit is the same.
    nonisolated static let largestFile = 100 * 1024 * 1024
    /// Files are read here and not on the main thread, a few at a time: a
    /// document can name many large files, or files on a slow disk. Every
    /// preview has its own readers, so one cannot hold up another.
    private let documentFiles = reader()
    /// Separate, so that a file that never arrives cannot hold up the page.
    private let rendererFiles = reader()

    private struct Request {
        let task: any WKURLSchemeTask
        /// A later task can get the address, and so the identity, of a stopped one.
        let number: Int
        let read: Operation
    }
    /// Requests that WebKit still waits for. It forbids answering any other.
    private var waiting: [ObjectIdentifier: Request] = [:]
    private var lastNumber = 0
    static let mostWaiting = 10_000

    /// The document's files as they were when the page got them, by address.
    private var states: [String: String] = [:]
    /// How often a file has changed since. The renderer adds it to the address.
    private(set) var versions: [String: Int] = [:]
    private var isLooking = false

    /// Calls `found` if a file that the page has asked for is another one now.
    func lookForChanges(_ found: @escaping @MainActor () -> Void) {
        let old = states
        guard !isLooking, !old.isEmpty else { return }
        isLooking = true
        documentFiles.addOperation { [weak self] in
            let new = old.keys.reduce(into: [String: String]()) { new, address in
                new[address] = URL(string: address).map(Self.state(of:))
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isLooking = false
                // The page can have asked for a file again meanwhile.
                let changed = new.filter { old[$0.key] != $0.value && old[$0.key] == self.states[$0.key] }
                self.states.merge(changed) { $1 }
                for address in changed.keys { self.versions[address, default: 0] += 1 }
                if !changed.isEmpty { found() }
            }
        }
    }

    /// Tells one version of a file from another. Empty if there is no file.
    nonisolated private static func state(of address: URL) -> String {
        var info = stat()
        guard stat(address.path(percentEncoded: false), &info) == 0 else { return "" }
        return "\(info.st_ino) \(info.st_size) \(info.st_mtimespec.tv_sec) \(info.st_mtimespec.tv_nsec)"
    }

    private static func address(_ url: URL) -> String {
        String(url.absoluteString.prefix { $0 != "?" && $0 != "#" })
    }

    /// WebKit does not stop the requests of a view that goes away.
    deinit {
        documentFiles.cancelAllOperations()
        rendererFiles.cancelAllOperations()
    }

    private static func reader() -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        // Every request that waits takes memory. No document shows so many files.
        guard waiting.count < Self.mostWaiting, let url = task.request.url, let fileURL = resolve(url) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let id = ObjectIdentifier(task)
        lastNumber += 1
        let number = lastNumber
        let read = BlockOperation { [weak self] in
            // Before the file is read: a change meanwhile is found later.
            let state = Self.state(of: fileURL)
            let data = Self.contents(of: fileURL)
            // Waits until the page has the data, so that no more than a few
            // files are in memory at a time.
            DispatchQueue.main.sync { self?.finish(id, number: number, url: url, fileURL: fileURL, state: state, data: data) }
        }
        waiting[id] = Request(task: task, number: number, read: read)
        (url.host == "app" ? rendererFiles : documentFiles).addOperation(read)
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        waiting.removeValue(forKey: ObjectIdentifier(task))?.read.cancel()
    }

    private func finish(_ id: ObjectIdentifier, number: Int, url: URL, fileURL: URL, state: String, data: Data?) {
        guard let task = waiting[id]?.task, waiting[id]?.number == number else { return }
        waiting[id] = nil
        if url.host == "doc" { states[Self.address(url)] = state }
        guard let data else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mimeType = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": mimeType, "Content-Length": String(data.count), "Cache-Control": "no-cache"]
        )!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    /// The contents of a regular file of acceptable size. A pipe or a device
    /// such as /dev/zero would never end, so opening must not wait either.
    nonisolated static func contents(of fileURL: URL) -> Data? {
        let path = fileURL.path(percentEncoded: false)
        var info = stat()
        // Merely opening a device can do something, such as resetting a serial board.
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        // Again for the file that was opened: it can have been replaced meanwhile.
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= largestFile else { return nil }
        // Read no more than that, even if the file grows meanwhile. pread leaves
        // the position alone: /dev/fd/N shares it with a file the app has open.
        var data = Data(count: Int(info.st_size))
        let length = data.withUnsafeMutableBytes { buffer -> Int in
            var done = 0
            while done < buffer.count {
                let count = pread(descriptor, buffer.baseAddress! + done, buffer.count - done, off_t(done))
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { return -1 }
                if count == 0 { break }
                done += count
            }
            return done
        }
        return length < 0 ? nil : data.prefix(length)
    }

    private func resolve(_ url: URL) -> URL? {
        switch url.host {
        case "app":
            let relative = url.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let candidate = Self.rendererRoot.appending(path: relative).standardizedFileURL
            // Never serve anything outside the bundled renderer directory.
            guard candidate.path.hasPrefix(Self.rendererRoot.standardizedFileURL.path + "/") else { return nil }
            return candidate
        case "doc":
            // As it is: to standardize a path, macOS can ask the disk.
            return Self.fileURL(for: url)
        default:
            return nil
        }
    }
}
