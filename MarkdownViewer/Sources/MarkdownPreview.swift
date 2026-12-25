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
    /// False while the preview is collapsed (Source mode): it then gives up focus.
    var isActive = true

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(LocalSchemeHandler(), forURLScheme: LocalSchemeHandler.scheme)
        configuration.userContentController.add(WeakMessageHandler(context.coordinator), name: "mdv")
        configuration.preferences.isElementFullscreenEnabled = false

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.isInspectable = true
        webView.allowsMagnification = true
        webView.setValue(false, forKey: "drawsBackground")
        webView.setAccessibilityIdentifier("MarkdownPreview")
        context.coordinator.webView = webView

        scrollSync.scrollPreview = { [weak coordinator = context.coordinator] line in
            coordinator?.scroll(toLine: line)
        }

        webView.load(URLRequest(url: URL(string: "mdv://app/index.html")!))
        context.coordinator.update(markdown: markdown.string, baseDirectory: baseDirectory)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if !isActive {
            DispatchQueue.main.async { [weak webView] in
                guard let webView, let window = webView.window,
                      let responder = window.firstResponder as? NSView, responder.isDescendant(of: webView) else { return }
                window.makeFirstResponder(nil)
            }
        }
        context.coordinator.update(markdown: markdown.string, baseDirectory: baseDirectory)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: MarkdownPreview
        weak var webView: WKWebView?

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

        init(_ parent: MarkdownPreview) {
            self.parent = parent
        }

        func update(markdown: String, baseDirectory: URL?) {
            // Compare with the newest requested text, not just the rendered one,
            // so typing and undoing within the debounce still renders the latest.
            let latest = pendingMarkdown ?? renderedMarkdown
            let latestBase = pendingMarkdown != nil ? pendingBase : renderedBase
            guard !markdown.isSameText(as: latest) || baseDirectory != latestBase else { return }
            pendingMarkdown = markdown
            pendingBase = baseDirectory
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
            guard isReady, webView != nil, let markdown = pendingMarkdown else { return }
            let base = pendingBase
            renderedMarkdown = markdown
            renderedBase = base
            pendingMarkdown = nil
            isStopped = false
            render(markdown, base: base)
        }

        private func render(_ markdown: String, base: URL?) {
            var options: [String: Any] = [:]
            if let base { options["baseURL"] = LocalSchemeHandler.documentURL(for: base, isDirectory: true).absoluteString }
            webView?.callAsyncJavaScript(
                "window.mdv.render(markdown, options)",
                arguments: ["markdown": markdown, "options": options],
                in: nil,
                in: .page,
                completionHandler: nil
            )
        }

        func scroll(toLine line: Double) {
            guard parent.syncEnabled, isReady else { return }
            webView?.callAsyncJavaScript("window.mdv.scrollToLine(line)", arguments: ["line": line], in: nil, in: .page, completionHandler: nil)
        }

        // MARK: Messages from the page

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            switch type {
            case "ready":
                isReady = true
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
                if let webView { SessionRecovery.shared.restorePreview(in: webView) }
            case "scroll":
                guard parent.syncEnabled, let line = PageValue.number(body["line"], in: PageValue.lines) else { break }
                let isScheduled = reportedLine != nil
                reportedLine = line
                guard !isScheduled else { break }
                // Finding a line takes long in a large text. Messages that
                // arrive meanwhile move the editor once, not once each.
                DispatchQueue.main.async { [weak self] in
                    guard let self, let line = reportedLine else { return }
                    reportedLine = nil
                    if parent.syncEnabled { parent.scrollSync.previewDidScroll(toLine: line) }
                }
            case "copy":
                if let text = body["text"] as? String {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            case "open":
                if let string = body["url"] as? String, string.utf8.count <= PageValue.longestURL,
                   let url = URL(string: string) {
                    open(url)
                }
            default:
                break
            }
        }

        private func open(_ url: URL) {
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
            let resolved = fileURL.resolvingSymlinksInPath()
            let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .isPackageKey, .contentTypeKey])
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
            if markdownExtensions.contains(ext) {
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
            // Showing a document that crashes the page every time would never end.
            if crashes.isExceeded(byCrashAt: .now) { isStopped = true }
            webView.reload()
        }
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

    static func fileURL(for url: URL) -> URL? {
        guard url.scheme == scheme, url.host == "doc" else { return nil }
        return URL(filePath: url.path(percentEncoded: false))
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

    private static func reader() -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let fileURL = resolve(url) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let id = ObjectIdentifier(task)
        lastNumber += 1
        let number = lastNumber
        let read = BlockOperation { [weak self] in
            let data = Self.contents(of: fileURL)
            // Waits until the page has the data, so that no more than a few
            // files are in memory at a time.
            DispatchQueue.main.sync { self?.finish(id, number: number, url: url, fileURL: fileURL, data: data) }
        }
        waiting[id] = Request(task: task, number: number, read: read)
        (url.host == "app" ? rendererFiles : documentFiles).addOperation(read)
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        waiting.removeValue(forKey: ObjectIdentifier(task))?.read.cancel()
    }

    private func finish(_ id: ObjectIdentifier, number: Int, url: URL, fileURL: URL, data: Data?) {
        guard let task = waiting[id]?.task, waiting[id]?.number == number else { return }
        waiting[id] = nil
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
            return Self.fileURL(for: url)?.standardizedFileURL
        default:
            return nil
        }
    }
}
