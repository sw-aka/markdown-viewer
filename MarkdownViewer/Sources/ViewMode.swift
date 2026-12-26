import SwiftUI

enum ViewMode: String, CaseIterable, Identifiable {
    case split
    case source
    case preview

    var id: Self { self }

    var title: String {
        switch self {
        case .split: "Side by Side"
        case .source: "Source"
        case .preview: "Preview"
        }
    }

    var systemImage: String {
        switch self {
        case .split: "rectangle.split.2x1"
        case .source: "chevron.left.forwardslash.chevron.right"
        case .preview: "eye"
        }
    }

    var shortcut: KeyEquivalent {
        switch self {
        case .split: "1"
        case .source: "2"
        case .preview: "3"
        }
    }

    /// How the panes move when the mode changes.
    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.35)
    }
}

/// The mode that new windows start in: the one chosen last, separately for files
/// and for the scratch pad.
extension ViewMode {
    private static func key(for kind: SessionWindowKind) -> String {
        switch kind {
        case .document: "lastViewMode"
        case .scratch: "lastScratchPadViewMode"
        }
    }

    /// A window without text never starts as Preview only: there would be
    /// nothing to read and nowhere to write.
    static func first(for kind: SessionWindowKind, isEmpty: Bool, in defaults: UserDefaults = .standard) -> ViewMode {
        let last = defaults.string(forKey: key(for: kind)).flatMap(ViewMode.init) ?? .split
        return isEmpty && last == .preview ? .split : last
    }

    func remember(for kind: SessionWindowKind, in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.key(for: kind))
    }
}

/// The View menu's modes, with a checkmark at the active one.
struct ViewModePicker: View {
    /// The active window's mode, or nil without a window that has one. Only for
    /// the checkmark: SwiftUI can be late, and then this is another window's.
    let mode: ViewMode?

    var body: some View {
        // Not a Picker: one that is disabled does not dim its items.
        ForEach(ViewMode.allCases) { item in
            Toggle(item.title, isOn: Binding { item == mode } set: { _ in item.showInFront() })
                .keyboardShortcut(item.shortcut, modifiers: .command)
                .disabled(mode == nil)
        }
    }
}

extension ViewMode {
    /// Changes the window in front to this mode.
    func showInFront() {
        guard let window = SessionRecovery.shared.frontEntry else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(Self.animation(reduceMotion: reduceMotion)) { window.mode.wrappedValue = self }
        remember(for: window.kind)
    }
}

/// The keys of the menu items that need a window with text.
enum WindowKeys {
    /// SwiftUI updates menu items only when their menu is opened. After it was
    /// opened with the settings in front, the items would stay dimmed and their
    /// keys dead. So a window with text in front gets these keys directly.
    static func listen() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event) ? nil : event
        }
    }

    private static func handle(_ event: NSEvent) -> Bool {
        // Sheets and panels keep their keys.
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              let key = event.characters(byApplyingModifiers: .command)?.lowercased(), NSApp.modalWindow == nil,
              let window = SessionRecovery.shared.frontEntry?.window, window === NSApp.keyWindow else { return false }
        if let mode = ViewMode.allCases.first(where: { String($0.shortcut.character) == key }) {
            ComposingTextView.endCompositions()
            mode.showInFront()
            return true
        }
        if key == "p", !UpdateController.shared.isInstalling {
            ComposingTextView.endCompositions()
            PaperCommands.start(.print)
            return true
        }
        return false
    }
}
