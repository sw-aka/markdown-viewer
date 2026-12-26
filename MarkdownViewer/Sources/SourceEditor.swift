import AppKit
import SwiftUI

/// NSTextView does not report a cancelled composition, although a composition
/// also deletes the selection it replaces. The same goes for an empty one that
/// comes without a composition. The document would keep that text.
final class ComposingTextView: NSTextView {
    /// The input method is told to stop, and its answer is not wanted.
    private var isEndingComposition = false

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard !isEndingComposition else { return }
        let wasComposing = hasMarkedText(), length = textStorage?.length
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        if !hasMarkedText(), wasComposing || textStorage?.length != length { didChangeText() }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard !isEndingComposition else { return }
        super.insertText(string, replacementRange: replacementRange)
    }

    /// Ends a composition with the characters that are seen. The input method
    /// hears of it afterwards and cannot put them in once more.
    func endComposition() {
        guard hasMarkedText() else { return }
        unmarkText()
        isEndingComposition = true
        inputContext?.discardMarkedText()
        isEndingComposition = false
    }

    /// Editors whose text changed a moment ago: their documents may not have it
    /// yet. SwiftUI hands it over after the event, and saving the documents
    /// before the app quits can come in between.
    private static var changed: [ComposingTextView] = []
    private static var changes = 0

    override func didChangeText() {
        super.didChangeText()
        Self.changes += 1
        let number = Self.changes
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if number == Self.changes { Self.changed = [] } }
        if !Self.changed.contains(self) { Self.changed.append(self) }
    }

    /// Before the app quits. An input method can finish a composition by itself
    /// when it sees Command-Q, so text of this very event counts as well.
    /// Returns the documents that got text.
    static func endCompositionsBeforeQuitting() -> [NSDocument] {
        var documents = endCompositions()
        for document in changed.compactMap(\.window).compactMap(NSDocumentController.shared.document(for:)) where !documents.contains(document) {
            document.updateChangeCount(.changeDone)
            documents.append(document)
        }
        return documents
    }

    /// Before a window closes, the app quits or a file is saved: ends the
    /// compositions in all windows, so that the documents have what is seen.
    /// Saving in the background does not, because that would break typing.
    /// Returns the documents, which count as edited from now on: SwiftUI tells
    /// them only at the end of the event.
    @discardableResult static func endCompositions() -> [NSDocument] {
        func editors(in view: NSView?) -> [ComposingTextView] {
            (view as? ComposingTextView).map { [$0] } ?? view?.subviews.flatMap(editors) ?? []
        }
        let editors = NSApp.windows.flatMap { editors(in: $0.contentView) }.filter { $0.hasMarkedText() }
        for editor in editors { editor.endComposition() }
        let documents = editors.compactMap(\.window).compactMap(NSDocumentController.shared.document(for:))
        for document in documents { document.updateChangeCount(.changeDone) }
        return documents
    }

    /// Menu commands, by mouse or key, except undo, which AppKit handles in a
    /// composition, and quit: it saves the documents within its own event, before
    /// SwiftUI hands them the text. So a composition ends when the menu bar opens,
    /// and Command-Q comes again once the documents have the text. Other ways to
    /// quit are left to the app delegate.
    /// And clicks above a window's content: its close button, tabs.
    static func endCompositionsBeforeCommands() {
        NotificationCenter.default.addObserver(forName: NSMenu.willSendActionNotification, object: nil, queue: nil) { note in
            let action = (note.userInfo?["MenuItem"] as? NSMenuItem)?.action
            guard action != Selector(("undo:")), action != Selector(("redo:")), action != #selector(NSApplication.terminate(_:)) else { return }
            MainActor.assumeIsolated { _ = endCompositions() }
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            let menu = (note.object as? NSMenu).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { if menu == NSApp.mainMenu.map(ObjectIdentifier.init) { endCompositions() } }
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "q", !endCompositions().isEmpty else { return event }
            DispatchQueue.main.async { NSApp.postEvent(event, atStart: false) }
            return nil
        }
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            if let window = event.window, !window.contentLayoutRect.contains(event.locationInWindow) { endCompositions() }
            return event
        }
    }
}

/// The close button of a window, also when VoiceOver presses it: then no click
/// comes first that would end a composition.
final class CloseButtonRelay: NSObject {
    private weak var button: NSButton?
    private weak var target: AnyObject?
    private let action: Selector?

    init(_ button: NSButton) {
        self.button = button
        target = button.target
        action = button.action
        super.init()
        button.target = self
        button.action = #selector(press)
    }

    func end() {
        guard let button, button.target === self else { return }
        button.target = target
        button.action = action
    }

    @objc private func press() {
        if ComposingTextView.endCompositions().isEmpty {
            close()
        } else {
            // Once the document has the text.
            DispatchQueue.main.async { self.close() }
        }
    }

    private func close() {
        if let action, let button { NSApp.sendAction(action, to: target, from: button) }
    }
}

/// While an update locks the editor, there is nothing to undo or redo. Text
/// cannot change then, and the step would be used up without a trace.
final class EditorUndoManager: UndoManager {
    weak var editor: NSTextView?
    private var isLocked: Bool { editor?.isEditable == false }

    /// Also while the editor is locked.
    var hasSteps: Bool { super.canUndo }
    override var canUndo: Bool { !isLocked && super.canUndo }
    override var canRedo: Bool { !isLocked && super.canRedo }
    override func undo() { if !isLocked { super.undo() } }
    override func redo() { if !isLocked { super.redo() } }
}

/// Plain-text Markdown editor backed by NSTextView, with light syntax colouring.
struct SourceEditor: NSViewRepresentable {
    @Binding var text: SourceText
    /// How the document's file is written: it belongs to the text.
    var format: Binding<TextFormat>? = nil
    @Environment(\.isEnabled) private var isEnabled
    let scrollSync: ScrollSync
    let syncEnabled: Bool
    var textScale = 1.0
    /// False while the editor is collapsed (Preview mode): it then gives up focus.
    var isActive = true
    /// True in Source-only mode: the editor takes focus when shown.
    var takesFocus = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        // TextKit 1: with TextKit 2, undo changes the text without telling the
        // delegate, so the document would keep, and save, the text before it.
        let textView = ComposingTextView(usingTextLayoutManager: false)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = .width
        textView.textContainer?.widthTracksTextView = true
        let scrollView = EditorScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        scrollView.hasVerticalScroller = true
        textView.frame.size = scrollView.contentSize
        scrollView.documentView = textView
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = true

        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        // Nothing goes into the text that was not typed: neither a guess at the
        // next word nor the result after "2+2=".
        textView.isAutomaticTextCompletionEnabled = false
        textView.inlinePredictionType = .no
        textView.mathExpressionCompletionType = .no
        // Two spaces end a line in Markdown. macOS would make a full stop of them,
        // and asks only this setting of the whole app, not the text view.
        UserDefaults.standard.set(false, forKey: "NSAutomaticPeriodSubstitutionEnabled")
        textView.textContainerInset = NSSize(width: 18, height: 20)
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.insertionPointColor = .controlAccentColor
        textView.setAccessibilityIdentifier("SourceEditor")
        textView.setAccessibilityLabel("Markdown source")

        textView.textStorage?.delegate = context.coordinator.highlighter
        context.coordinator.textView = textView
        context.coordinator.undoManager.editor = textView
        textView.string = text.string
        context.coordinator.applyTextSize()
        scrollView.coordinator = context.coordinator

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.boundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.textDidProcessEditing(_:)),
            name: NSTextStorage.didProcessEditingNotification,
            object: textView.textStorage
        )
        scrollSync.scrollEditor = { [weak coordinator = context.coordinator] line in
            coordinator?.scroll(toLine: line)
        }
        scrollSync.isWritingAtEnd = { [weak coordinator = context.coordinator] in coordinator?.isWritingAtEnd() == true }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        context.coordinator.hideWhenCollapsed()
        // While an input method composes, the editor also holds characters that
        // are not final and that the document does not have. Taking them away
        // would break typing, so then look for a change of the document itself.
        let isComposing = textView.hasMarkedText()
        let isOutsideChange = isComposing ? text != context.coordinator.knownText : !textView.string.isSameText(as: text.string)
        // First, because ending the composition below reports newer text.
        context.coordinator.knownText = text
        context.coordinator.replacedText = nil
        let oldFormat = context.coordinator.knownFormat
        context.coordinator.knownFormat = format?.wrappedValue
        if isOutsideChange {
            context.coordinator.show(text, replacing: oldFormat)
        } else if context.coordinator.pending != nil, text != context.coordinator.pending {
            // The document has gone back to what the editor shows.
            context.coordinator.pending = nil
        } else if let oldFormat {
            context.coordinator.takeOutsideFormat(replacing: oldFormat)
        }
        // Locking the editor makes AppKit commit what is being composed, so the
        // new text of the document must be in place before that.
        textView.isEditable = isEnabled
        if context.coordinator.shownScale != TextSize.clamped(textScale) { context.coordinator.changeTextSize() }
        // Keystrokes must not go to a collapsed editor.
        let focus = takesFocus && !context.coordinator.hadFocusRequest
        let active = isActive
        DispatchQueue.main.async { [weak textView] in
            guard let textView, let window = textView.window else { return }
            if !active, window.firstResponder === textView {
                window.makeFirstResponder(nil)
            } else if focus {
                window.makeFirstResponder(textView)
            }
        }
        SessionRecovery.shared.restoreEditor(in: textView)
        context.coordinator.hadFocusRequest = takesFocus
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SourceEditor {
            didSet { if parent.isActive, !oldValue.isActive { editorWasShown() } }
        }
        weak var textView: ComposingTextView?
        var hadFocusRequest = false
        /// The document's text as the editor last received or sent it.
        var knownText: SourceText
        var knownFormat: TextFormat?
        /// The document's text before the first edit since the last update of
        /// the window, in case the document still answers with it.
        var replacedText: SourceText?
        /// The editor keeps its own undo stack (fine-grained typing undo),
        /// separate from the document's, which SwiftUI also writes to.
        let undoManager = EditorUndoManager()
        /// A text from elsewhere that takes the place of the editor's as soon as
        /// the last undo step has ended. Until then the document does not get the
        /// editor's text any more: undo will bring that back.
        var pending: SourceText?
        let highlighter = LiveHighlighter()

        func undoManager(for view: NSTextView) -> UndoManager? { undoManager }

        init(_ parent: SourceEditor) {
            self.parent = parent
            knownText = parent.text
            knownFormat = parent.format?.wrappedValue
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            highlight()
            let text = SourceText(textView.string)
            // Writing equal text would still mark the document as edited.
            guard text != knownText, pending == nil else { return }
            // Another text has come in that the editor does not show yet. It
            // must not be lost: it takes the place of this one, which undo
            // brings back.
            let new = parent.text
            if new != knownText, new != text, new != replacedText {
                knownText = new
                let oldFormat = knownFormat
                knownFormat = parent.format?.wrappedValue
                return show(new, replacing: oldFormat, afterEvent: true)
            }
            if replacedText == nil { replacedText = knownText }
            knownText = text
            parent.text = text
        }

        /// Shows another text of the document. What was typed or composed last
        /// can still have an open undo step. Only the end of an event may end it:
        /// closed by hand, NSUndoManager throws at the next key, which is lost.
        func show(_ new: SourceText, replacing oldFormat: TextFormat?, afterEvent: Bool = false) {
            guard let textView else { return }
            pending = new
            guard !afterEvent, undoManager.groupingLevel == 0 else {
                if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                  context: nil, subtype: 0, data1: 0, data2: 0) { NSApp.postEvent(event, atStart: false) }
                return DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
                    guard let self, pending == new else { return }
                    show(new, replacing: oldFormat)
                }
            }
            let isComposing = textView.hasMarkedText(), length = (new.string as NSString).length
            let selection = textView.selectedRanges.map { value -> NSValue in
                let range = value.rangeValue
                let location = min(range.location, length)
                // What is selected in a composition says nothing about the new
                // text, and a late answer would replace the selection.
                return NSValue(range: NSRange(location: location, length: isComposing ? 0 : min(range.length, length - location)))
            }
            takeOutsideChange(new.string, replacing: oldFormat)
            pending = nil
            highlight()
            textView.selectedRanges = selection.isEmpty ? [NSValue(range: NSRange(location: length, length: 0))] : selection
        }

        /// Shows text from elsewhere (another program changed the file, revert).
        /// It may replace writing that was never saved, so undo brings that
        /// back, with the steps before it. Without such writing there is nothing
        /// to undo: undo must not take a file away that was only opened.
        private func takeOutsideChange(_ string: String, replacing oldFormat: TextFormat?) {
            guard let textView else { return }
            // An update locks the editor. Its writing must stay in undo, too.
            let isEditable = textView.isEditable
            textView.isEditable = true
            defer { textView.isEditable = isEditable }
            // What is being composed is writing as well.
            textView.endComposition()
            if undoManager.canUndo {
                let isReplaced = asOutsideStep {
                    if let oldFormat { registerUndo(to: oldFormat) }
                    let whole = NSRange(location: 0, length: textView.textStorage?.length ?? 0)
                    guard textView.shouldChangeText(in: whole, replacementString: string) else { return false }
                    textView.replaceCharacters(in: whole, with: string)
                    textView.didChangeText()
                    textView.breakUndoCoalescing()
                    return true
                }
                if isReplaced { return }
            }
            undoManager.removeAllActions()
            textView.string = string
        }

        /// The file was written in another way, with the same text. Undo shows
        /// nothing for this step, but the steps before it belong to the old way.
        func takeOutsideFormat(replacing oldFormat: TextFormat) {
            guard undoManager.hasSteps, parent.format.map({ $0.wrappedValue != oldFormat }) == true else { return }
            asOutsideStep { registerUndo(to: oldFormat) }
        }

        /// A step of its own, so that typing right after it is another.
        private func asOutsideStep<Result>(_ change: () -> Result) -> Result {
            textView?.breakUndoCoalescing()
            undoManager.groupsByEvent = false
            undoManager.beginUndoGrouping()
            defer {
                undoManager.setActionName("Change from Outside")
                undoManager.endUndoGrouping()
                undoManager.groupsByEvent = true
            }
            return change()
        }

        /// Undo that brings back the text of another version of the file also
        /// brings back how that was written, or its bytes would be damaged.
        private func registerUndo(to format: TextFormat) {
            guard let document = parent.format, document.wrappedValue != format else { return }
            undoManager.registerUndo(withTarget: self) { coordinator in
                // While an update locks the editor, undo cannot change its text.
                guard let document = coordinator.parent.format, coordinator.textView?.isEditable == true else { return }
                let current = document.wrappedValue
                document.wrappedValue = format
                coordinator.knownFormat = format
                coordinator.registerUndo(to: current)
            }
        }

        // MARK: Text size

        /// The size that the text has now.
        private(set) var shownScale = 1.0

        func highlight() {
            if let storage = textView?.textStorage { highlighter.update(storage, scale: shownScale) }
        }

        func applyTextSize() {
            guard let textView else { return }
            shownScale = TextSize.clamped(parent.textScale)
            textView.font = MarkdownHighlighter.font(scale: shownScale)
            textView.typingAttributes = MarkdownHighlighter.baseAttributes(scale: shownScale)
            highlight()
        }

        /// Another size moves every line: the one at the top stays there, and an
        /// insertion point that is in view stays in view.
        func changeTextSize() {
            if let textView, textView.frame.width >= narrowest {
                if place == nil { place = topVisibleLine() }
                showsCaret = isCaretVisible()
            }
            isKeepingPlace = true
            applyTextSize()
            if let place { move(to: place, showingCaret: showsCaret) }
            isKeepingPlace = false
        }

        // MARK: Collapsing

        private var hiding: Task<Void, Never>?

        /// Tab must not reach text that nobody can see. The text stays until
        /// the pane has closed.
        func hideWhenCollapsed() {
            if parent.isActive {
                hiding?.cancel()
                hiding = nil
                textView?.isHidden = false
            } else if hiding == nil {
                hiding = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled, let self, !parent.isActive else { return }
                    textView?.isHidden = true
                }
            }
        }

        // MARK: Scroll sync and the reader's place

        /// The line at the top of the editor. It stays there when the width
        /// changes, until the reader scrolls or the text is edited.
        private var place: Double?
        /// The insertion point was in view with `place`, and stays in view when
        /// another width needs more rows: the writer goes on there.
        private var showsCaret = false
        /// The width at which `place` was last kept, with the scroller.
        private var keptWidth: CGFloat = 0
        /// The editor is scrolling to `place`, not the reader.
        private var isKeepingPlace = false
        private var knownLineStarts: [Int]?
        /// A narrower editor is hidden, or on its way there: its text is not
        /// laid out for that.
        private let narrowest: CGFloat = 200

        @objc func boundsDidChange(_ notification: Notification) {
            // Only a visible editor is scrolled by the reader.
            guard !isKeepingPlace, parent.isActive, let line = topVisibleLine() else { return }
            place = line
            parent.scrollSync.editorDidScroll(toLine: line)
        }

        @objc func textDidProcessEditing(_ notification: Notification) {
            guard let storage = notification.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
            knownLineStarts = nil
            place = nil
            showsCaret = false
        }

        /// Makes a change that may give the text another width, and with it
        /// other line breaks.
        func keepPlace(during change: () -> Void) {
            guard !isKeepingPlace, let textView, let scrollView = textView.enclosingScrollView else { return change() }
            // An edit may get here in the middle of the layout: only a new
            // width of the editor itself is a reason to ask for the top line.
            if scrollView.frame.width != keptWidth, textView.frame.width >= narrowest {
                if place == nil { place = topVisibleLine() }
                showsCaret = isCaretVisible()
            }
            keptWidth = scrollView.frame.width
            var width = textView.frame.width
            isKeepingPlace = true
            change()
            // A scroller that comes or goes changes the width once more.
            for _ in 0..<2 where textView.frame.width != width {
                width = textView.frame.width
                if let place { move(to: place, showingCaret: showsCaret) }
            }
            isKeepingPlace = false
        }

        /// The editor was hidden: goes to where the reader is in the preview.
        private func editorWasShown() {
            guard let line = parent.scrollSync.line else { return }
            // The reader scrolled the preview: the insertion point is elsewhere.
            if let place, abs(place - line) > 1 { showsCaret = false }
            isKeepingPlace = true
            move(to: line)
            isKeepingPlace = false
        }

        func scroll(toLine line: Double) {
            // Int(line) stops the app for a number that is not finite or too large.
            guard parent.syncEnabled, line.isFinite else { return }
            move(to: line)
        }

        /// Fractional source line at the top. Like in the preview, the top is
        /// where line 0 starts in an editor that is not scrolled.
        private func topVisibleLine() -> Double? {
            guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer,
                  let clip = textView.enclosingScrollView?.contentView, textView.frame.width >= narrowest else { return nil }
            let y = clip.bounds.minY
            guard y > 0, textView.textStorage?.length ?? 0 > 0 else { return 0 }
            let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: y), in: container)
            // The layout made the text view shorter and moved it: that was reported.
            guard clip.bounds.minY == y else { return nil }
            let line = lineStarts.lineIndex(at: layoutManager.characterIndexForGlyph(at: glyph))
            // Interpolate within a wrapped line for smooth syncing.
            let rows = rows(ofLine: line, in: layoutManager)
            guard rows.height > 0 else { return Double(line) }
            return Double(line) + min(max((y - rows.top) / rows.height, 0), 1)
        }

        private func move(to line: Double, showingCaret: Bool = false) {
            place = line
            guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer,
                  let scrollView = textView.enclosingScrollView, textView.frame.width >= narrowest else { return }
            let clip = scrollView.contentView
            let line = min(max(line, 0), Double(lineStarts.count))
            let whole = min(Int(line), lineStarts.count - 1)
            let rows = rows(ofLine: whole, in: layoutManager)
            var y = rows.top + rows.height * (line - Double(whole))
            if showingCaret, let caret = caretRow(in: layoutManager) { y = min(max(y, caret.maxY - clip.bounds.height), caret.minY) }
            // The editor is only as high as the text that is laid out.
            layoutManager.ensureLayout(forBoundingRect: NSRect(x: 0, y: y, width: container.size.width, height: clip.bounds.height), in: container)
            let target = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size))
            clip.scroll(to: target.origin)
            scrollView.reflectScrolledClipView(clip)
            // Near the end the editor cannot go all the way.
            place = line
        }

        /// The row with the insertion point, in the editor.
        private func caretRow(in layoutManager: NSLayoutManager) -> NSRect? {
            guard let textView, let string = textView.textStorage?.mutableString, string.length > 0 else { return nil }
            let caret = textView.selectedRange().location
            let glyph = layoutManager.glyphIndexForCharacter(at: min(caret, string.length - 1))
            let row = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            // After a final line end it has an empty row of its own.
            let isBelow = caret == string.length && [10, 13].contains(string.character(at: caret - 1))
            return row.offsetBy(dx: 0, dy: textView.textContainerOrigin.y + (isBelow ? row.height : 0))
        }

        /// Something was written, the insertion point is on one of the last lines
        /// and the end of the text is in view.
        func isWritingAtEnd() -> Bool {
            guard parent.isActive, undoManager.canUndo, let textView, let string = textView.textStorage?.mutableString,
                  let visible = textView.enclosingScrollView?.contentView.bounds, textView.frame.width >= narrowest,
                  visible.maxY >= textView.frame.height - textView.textContainerInset.height - 1 else { return false }
            let caret = NSMaxRange(textView.selectedRange())
            // The rest of a table row, or the end of a code block.
            return string.length - caret <= 200 && sourceLineStarts(of: string.substring(from: caret) as NSString).count <= 3
        }

        private func isCaretVisible() -> Bool {
            guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer,
                  let visible = textView.enclosingScrollView?.contentView.bounds else { return false }
            // First by position: a far insertion point needs no layout then.
            let glyphs = layoutManager.glyphRange(forBoundingRect: visible.offsetBy(dx: 0, dy: -textView.textContainerOrigin.y), in: container)
            let characters = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let caret = textView.selectedRange().location
            guard caret >= characters.location, caret <= NSMaxRange(characters), let row = caretRow(in: layoutManager) else { return false }
            return row.midY > visible.minY && row.midY < visible.maxY
        }

        /// Where a source line is, from the first to the last row it wraps into.
        /// Asks for two rows only, however long the line is.
        private func rows(ofLine line: Int, in layoutManager: NSLayoutManager) -> (top: CGFloat, height: CGFloat) {
            let length = textView?.textStorage?.length ?? 0
            guard length > 0 else { return (0, 0) }
            let start = lineStarts[line]
            let end = line + 1 < lineStarts.count ? lineStarts[line + 1] : length
            func row(at character: Int) -> NSRect {
                layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: character), effectiveRange: nil)
            }
            // The empty line after a final line end has no characters.
            guard start < length else { return (row(at: length - 1).maxY, 0) }
            let top = row(at: start).minY
            return (top, row(at: max(start, end - 1)).maxY - top)
        }

        /// Read again after an edit only, so that scrolling a long text is quick.
        private var lineStarts: [Int] {
            if let knownLineStarts { return knownLineStarts }
            let starts = sourceLineStarts(of: textView?.textStorage?.mutableString ?? "")
            knownLineStarts = starts
            return starts
        }
    }
}

/// Tells the coordinator when the text may get another width: the window or the
/// divider moved, the mode changes, or a scroller appears.
final class EditorScrollView: NSScrollView {
    weak var coordinator: SourceEditor.Coordinator?

    override func tile() {
        guard let coordinator else { return super.tile() }
        coordinator.keepPlace { super.tile() }
    }
}
