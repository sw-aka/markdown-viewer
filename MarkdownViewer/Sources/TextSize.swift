import SwiftUI

/// Text size of the editor and the preview, one for all windows.
nonisolated enum TextSize {
    static let key = "textScale"
    static let steps: [Double] = [0.75, 0.85, 1, 1.15, 1.3, 1.5, 1.75, 2, 2.5, 3]

    /// A size that can be shown. Anything can be in the stored settings.
    static func clamped(_ scale: Double) -> Double {
        guard scale.isFinite else { return 1 }
        return min(max(scale, steps.first!), steps.last!)
    }

    /// The next step, or the same size at the end.
    static func larger(than scale: Double) -> Double {
        let scale = clamped(scale)
        return steps.first { $0 > scale + 0.001 } ?? scale
    }

    static func smaller(than scale: Double) -> Double {
        let scale = clamped(scale)
        return steps.last { $0 < scale - 0.001 } ?? scale
    }
}

/// View menu items for the text size. ⌘0 opens the Scratch Pad, so the actual
/// size has the shortcut it has in Xcode.
struct TextSizeCommands: Commands {
    var body: some Commands {
        CommandGroup(before: .toolbar) {
            TextSizeMenu()
            Divider()
        }
    }
}

struct TextSizeMenu: View {
    @AppStorage(TextSize.key) private var scale = 1.0

    var body: some View {
        Button("Larger Text") { scale = TextSize.larger(than: scale) }
            .keyboardShortcut("+", modifiers: .command)
            .disabled(TextSize.larger(than: scale) == TextSize.clamped(scale))
        Button("Smaller Text") { scale = TextSize.smaller(than: scale) }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(TextSize.smaller(than: scale) == TextSize.clamped(scale))
        Button("Actual Size") { scale = 1 }
            .keyboardShortcut("0", modifiers: [.command, .control])
            .disabled(TextSize.clamped(scale) == 1)
    }
}

/// ⌘= also makes the text larger: "+" is on that key, with Shift, on many keyboards.
struct TextSizeKey: NSViewRepresentable {
    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) {}

    final class KeyView: NSView {
        var defaults = UserDefaults.standard

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard event.type == .keyDown, modifiers == .command, event.charactersIgnoringModifiers == "=" else {
                return super.performKeyEquivalent(with: event)
            }
            let scale = defaults.object(forKey: TextSize.key) as? Double ?? 1
            defaults.set(TextSize.larger(than: scale), forKey: TextSize.key)
            return true
        }
    }
}
