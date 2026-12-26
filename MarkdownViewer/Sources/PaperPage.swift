import AppKit
import WebKit

/// Size and margins of the paper.
extension NSPrintInfo {
    /// The user's paper and orientation with this app's margins. A copy: the
    /// shared settings stay as they are.
    static func forDocuments(from shared: NSPrintInfo = .shared) -> NSPrintInfo {
        let info = shared.copy() as! NSPrintInfo
        // 19 mm, wide enough for every printer and for a hole punch.
        info.topMargin = 54
        info.bottomMargin = 54
        info.leftMargin = 54
        info.rightMargin = 54
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        // Page Setup takes any number. Text is 5.5 points high at half the size.
        let scale = shared.scalingFactor
        info.scalingFactor = scale.isFinite && scale > 0 ? min(max(scale, 0.5), 2) : 1
        return info
    }

    /// The space for one page in CSS pixels. WebKit prints 1.25 of them per
    /// point, and at a smaller scale there is space for more.
    var pageSizeInPixels: NSSize {
        NSSize(width: max(200, (paperSize.width - leftMargin - rightMargin) * 1.25) / scalingFactor,
               height: max(200, (paperSize.height - topMargin - bottomMargin) * 1.25) / scalingFactor)
    }
}

/// A preview page of its own for one printout, laid out for paper.
///
/// The preview in the window is not printed because it can be dark, zero points
/// wide (Source mode), behind the text by a moment, scrolled, zoomed or showing
/// an expanded diagram. This page has the same content and security rules, but
/// it cannot send the app anything: no message handler is installed.
final class PaperPage: NSObject, WKNavigationDelegate {
    enum Outcome {
        case complete
        /// Pictures or diagrams are missing: they took too long.
        case incomplete
        case tooLong
        case failed
    }

    /// A document can ask for millions of pages with one number, and would keep
    /// the app busy with them for minutes.
    static let mostPages = 2000

    private enum Reply { case yes, no, error, silence }

    let webView: WKWebView
    private let window: NSWindow
    private let pageSize: NSSize
    private let scale: Double
    private var waiting: CheckedContinuation<Reply, Never>?
    private var question = 0
    private var isClosed = false
    private var hasStopped = false

    init(printInfo: NSPrintInfo) {
        pageSize = printInfo.pageSizeInPixels
        scale = printInfo.scalingFactor
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(LocalSchemeHandler(), forURLScheme: LocalSchemeHandler.scheme)
        configuration.preferences.isElementFullscreenEnabled = false
        // Off by default. Code blocks, alerts and table rows need theirs.
        configuration.preferences.shouldPrintBackgrounds = true
        // WebKit pauses a page that nobody sees after some seconds, with its timers.
        configuration.preferences.inactiveSchedulingPolicy = .none

        let frame = NSRect(origin: .zero, size: pageSize)
        webView = WKWebView(frame: frame, configuration: configuration)
        // Light, for the diagrams, maps and pictures as well as the styles.
        webView.appearance = NSAppearance(named: .aqua)
        // Measured and drawn with the same styles.
        webView.mediaType = "print"
        webView.setAccessibilityElement(false)

        // WebKit only works at full speed inside a window. Nobody sees this one.
        window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.transient, .ignoresCycle]
        window.setAccessibilityElement(false)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.contentView = webView
        super.init()
        webView.navigationDelegate = self
        window.orderBack(nil)
    }

    /// Shows the text and waits for diagrams, formulas and pictures, but not
    /// longer than `limit` seconds.
    func show(_ markdown: String, baseDirectory: URL?, limit: Double) async -> Outcome {
        let loaded = await ask(within: 10) { self.webView.load(URLRequest(url: Self.address)) }
        guard loaded == .yes else { return .failed }
        var options: [String: Any] = ["limit": limit * 1000, "pageWidth": pageSize.width, "pageHeight": pageSize.height, "scale": scale]
        options.merge(await LocalSchemeHandler.folderOptions(for: baseDirectory)) { $1 }
        let result = await run("return await window.mdv.renderForPaper(markdown, options)",
                               arguments: ["markdown": markdown, "options": options], within: limit + 3)
        guard result != .error else { return .failed }
        // Also asked because a page that is stuck would block the print panel for good.
        switch await run("return document.documentElement.scrollHeight <= height",
                         arguments: ["height": pageSize.height * Double(Self.mostPages)], within: 10) {
        case .yes: return result == .yes ? .complete : .incomplete
        case .no: return .tooLong
        case .error, .silence: return .failed
        }
    }

    /// Whether the document is still there. Once the page's process has ended,
    /// WebKit prints empty pages and reports no error.
    func isIntact() async -> Bool {
        let reply = await run("return window.mdv !== undefined", within: 5)
        // A page that is only busy has not lost anything.
        return !hasStopped && (reply == .yes || reply == .silence)
    }

    /// Stops waiting and gives up the page.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        answer(question, .error)
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.endProcess()
        window.contentView = nil
        window.close()
    }

    // MARK: Questions to the page, one at a time

    /// The page may answer anything, or never. Only `true` counts as yes.
    private func run(_ script: String, arguments: [String: Any] = [:], within seconds: Double) async -> Reply {
        await ask(within: seconds) {
            let number = self.question
            self.webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { [weak self] result in
                switch result {
                case .success(let value): self?.answer(number, value as? Bool == true ? .yes : .no)
                case .failure: self?.answer(number, .error)
                }
            }
        }
    }

    private func ask(within seconds: Double, _ start: () -> Void) async -> Reply {
        guard !isClosed else { return .error }
        question += 1
        let number = question
        let limit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.answer(number, .silence) }
        }
        defer { limit.cancel() }
        return await withCheckedContinuation { continuation in
            waiting = continuation
            start()
        }
    }

    /// Late answers to an earlier question are dropped.
    private func answer(_ number: Int, _ reply: Reply) {
        guard number == question, let continuation = waiting else { return }
        waiting = nil
        continuation.resume(returning: reply)
    }

    // MARK: Navigation

    private static let address = URL(string: "mdv://app/index.html")!

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.targetFrame?.isMainFrame == true && action.request.url == Self.address ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { answer(question, .yes) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { answer(question, .error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { answer(question, .error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        hasStopped = true
        answer(question, .error)
    }
}
