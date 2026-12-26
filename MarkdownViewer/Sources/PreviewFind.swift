import SwiftUI
import WebKit

/// Find in the preview of one window. The editor keeps its own find bar.
@Observable
final class PreviewFinder {
    enum Command: Equatable { case open, next, previous }
    /// When Command-F and its relatives belong to the preview.
    enum Scope {
        /// The preview is hidden.
        case never
        /// Both panes are visible: only while the page or the bar has the focus.
        case whenFocused
        /// The preview is the only pane.
        case always
    }

    private(set) var isShown = false
    /// Grows with every request to put the focus into the search field.
    private(set) var focusRequests = 0
    private(set) var isNotFound = false
    var isFieldFocused = false
    var query = "" {
        didSet { if query != oldValue { queryChanged() } }
    }

    /// The bar was opened by a search command, and not only to say "Not found".
    @ObservationIgnored private var isFocusRequested = false
    @ObservationIgnored weak var webView: WKWebView?
    @ObservationIgnored var scope = Scope.never
    /// The text that the page's selection belongs to.
    @ObservationIgnored private var searched: String?
    /// Results of older searches are ignored.
    @ObservationIgnored private var latest = 0
    @ObservationIgnored private var pending: Task<Void, Never>?
    /// Replaced in checks.
    @ObservationIgnored var announce: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    /// The command for a key, or nil if the key belongs to someone else.
    static func command(key: String, modifiers: NSEvent.ModifierFlags) -> Command? {
        switch (key.lowercased(), modifiers.intersection([.command, .shift, .option, .control])) {
        case ("f", .command): .open
        case ("g", .command): .next
        case ("g", [.command, .shift]): .previous
        default: nil
        }
    }

    /// Whether keys really go to the search field. The editor's own find bar has
    /// one too, inside its scroll view.
    var isFieldEditing: Bool {
        guard let text = webView?.window?.firstResponder as? NSTextView, text.isFieldEditor else { return false }
        return !sequence(first: text as NSView, next: \.superview).contains { $0 is NSScrollView }
    }

    /// Whether the search field may still take the focus: not from someone who
    /// went on to write in the editor, nor after the bar has closed.
    var wantsField: Bool {
        guard isShown, isFocusRequested, !isFieldEditing else { return false }
        guard let text = webView?.window?.firstResponder as? NSTextView else { return true }
        return text.isFieldEditor
    }

    func accepts(pageHasFocus: Bool) -> Bool {
        switch scope {
        case .never: false
        case .whenFocused: pageHasFocus || isFieldFocused
        case .always: true
        }
    }

    func perform(_ command: Command) {
        if command == .open || query.isEmpty {
            // The editor may have the focus, even while it is hidden. From here
            // on this means that someone went back to it.
            if let webView, let text = webView.window?.firstResponder as? NSTextView, !text.isFieldEditor {
                webView.window?.makeFirstResponder(webView)
            }
            isShown = true
            isFocusRequested = true
            focusRequests += 1
        } else {
            search(backwards: command == .previous)
        }
    }

    /// `returnsFocus` gives the focus back to the page, but never takes it from
    /// someone who meanwhile writes in the editor.
    func close(returnsFocus: Bool = true) {
        guard isShown else { return }
        pending?.cancel()
        latest += 1
        isShown = false
        isNotFound = false
        isFieldFocused = false
        isFocusRequested = false
        guard returnsFocus, let webView, let window = webView.window else { return }
        if let text = window.firstResponder as? NSTextView, !text.isFieldEditor { return }
        window.makeFirstResponder(webView)
    }

    /// The page shows other text now, so "Not found" may be wrong.
    func pageDidRender() {
        guard isNotFound else { return }
        // Someone who types in the editor must not see the preview jump.
        if isFieldFocused { search(isExplicit: false) } else { isNotFound = false }
    }

    private func queryChanged() {
        pending?.cancel()
        latest += 1
        isNotFound = false
        guard !query.isEmpty else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.search(isExplicit: false)
        }
    }

    func search(backwards: Bool = false, isExplicit: Bool = true) {
        pending?.cancel()
        latest += 1
        let number = latest, text = query
        guard !text.isEmpty, let webView else { return }
        // WebKit searches from the end of the selection. A longer text must
        // also be found where the shorter one was.
        let isNew = searched != text
        searched = text
        pending = Task { [weak self] in
            if isNew {
                _ = try? await webView.callAsyncJavaScript(
                    "const s = getSelection(); if (s.rangeCount) s.collapseToStart()", in: nil, contentWorld: .defaultClient)
            }
            guard number == self?.latest else { return }
            let configuration = WKFindConfiguration()
            configuration.backwards = backwards
            configuration.caseSensitive = false
            configuration.wraps = true
            let isFound = (try? await webView.find(text, configuration: configuration))?.matchFound ?? false
            guard let self, number == latest else { return }
            isNotFound = !isFound
            if !isFound {
                // Find Next also works without the bar, but must say this.
                isShown = true
                announce("Not found")
            } else if isExplicit {
                announce("Found")
            }
        }
    }
}

/// Edit > Find while the search field of the preview has the focus. AppKit asks
/// the text of the field first, which refuses, and dims the menu. So the items
/// go straight to the preview while the menu is open.
enum FindMenu {
    static func install() {
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { aim(at: NSApp.keyWindow.flatMap(searchedPreview)) }
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { _ in
            // After the chosen command. Keys must find their own way again.
            RunLoop.main.perform { MainActor.assumeIsolated { aim(at: nil) } }
        }
    }

    /// The preview whose search field is being typed in.
    static func searchedPreview(in window: NSWindow) -> PreviewWebView? {
        var views = window.contentView.map { [$0] } ?? []
        while let view = views.popLast() {
            if let web = view as? PreviewWebView, web.finder?.isFieldEditing == true { return web }
            views += view.subviews
        }
        return nil
    }

    static func aim(at preview: PreviewWebView?) {
        var menus = NSApp.mainMenu.map { [$0] } ?? []
        while let menu = menus.popLast() {
            for item in menu.items {
                if let submenu = item.submenu { menus.append(submenu) }
                if item.action == #selector(NSResponder.performTextFinderAction(_:)) { item.target = preview }
            }
        }
    }
}

struct PreviewFindBar: View {
    @Bindable var finder: PreviewFinder
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Find in Preview", text: $finder.query)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .onSubmit {
                        finder.search()
                        isFocused = true
                    }
                    .onExitCommand { finder.close() }
                if finder.isNotFound {
                    Text("Not found")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(.quaternary, in: .rect(cornerRadius: 6))
            Button("Find Previous", systemImage: "chevron.left") { finder.perform(.previous) }
                .help("Find Previous (⇧⌘G)")
                .disabled(finder.query.isEmpty)
            Button("Find Next", systemImage: "chevron.right") { finder.perform(.next) }
                .help("Find Next (⌘G)")
                .disabled(finder.query.isEmpty)
            Button("Close Find Bar", systemImage: "xmark") { finder.close() }
                .help("Close (Escape)")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Find in Preview")
        .task(id: finder.focusRequests) {
            // Command-F once more: the next key replaces the old search.
            if isFocused, finder.isFieldEditing { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
            // SwiftUI forgets the request while the bar is not in the window
            // yet, and does nothing if it believes that the field has the focus.
            for _ in 0..<20 {
                guard finder.wantsField, !Task.isCancelled else { return }
                isFocused = false
                await Task.yield()
                isFocused = true
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        .onChange(of: isFocused) { finder.isFieldFocused = isFocused }
        .onDisappear { finder.isFieldFocused = false }
    }
}
