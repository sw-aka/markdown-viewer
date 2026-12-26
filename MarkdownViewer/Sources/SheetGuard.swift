import AppKit

/// AppKit freezes for good if a file is saved, renamed or moved once more while
/// it asks what to do with a change by another program. So nothing of the kind
/// starts while a window asks something.
enum SheetGuard {
    static func install() {
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { block(window) }
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { hideSubmenus() }
        }
        // A question can also come up while the menu is open.
        NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { NSApp.mainMenu?.cancelTracking() }
        }
    }

    /// Share and Revert To go to the document without asking any window, and
    /// AppKit always enables a submenu. So they are gone while it asks something.
    static func hideSubmenus() {
        let save = #selector(NSDocument.save(_:))
        for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] {
            guard let index = menu.items.firstIndex(where: { $0.action == save }) else { continue }
            for item in menu.items[index...] where item.hasSubmenu { item.isHidden = isAsking }
        }
    }

    /// Whether the main window has a sheet.
    static var isAsking: Bool { NSApp.mainWindow?.attachedSheet != nil }

    /// Document commands go from the key window to the main window's document.
    /// They stop at a sheet, and at a panel or popover in front of one. A popover
    /// already has a next responder, which gets everything else as before.
    static func block(_ window: NSWindow?) {
        guard let window, window.sheetParent != nil || !window.canBecomeMain, !(window.nextResponder is SheetBlocker) else { return }
        let blocker = SheetBlocker()
        blocker.nextResponder = window.nextResponder
        window.nextResponder = blocker
        // A window does not keep its next responder alive.
        objc_setAssociatedObject(window, &blockerKey, blocker, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private static var blockerKey: UInt8 = 0
}

/// Takes the document commands, does nothing, and dims their menu items.
final class SheetBlocker: NSResponder, NSUserInterfaceValidations {
    @objc(saveDocument:) func save(_ sender: Any?) {}
    @objc(saveDocumentAs:) func saveAs(_ sender: Any?) {}
    @objc(saveDocumentTo:) func saveTo(_ sender: Any?) {}
    @objc(duplicateDocument:) func duplicate(_ sender: Any?) {}
    @objc(renameDocument:) func rename(_ sender: Any?) {}
    @objc(moveDocument:) func move(_ sender: Any?) {}
    @objc(moveDocumentToUbiquityContainer:) func moveToCloud(_ sender: Any?) {}
    @objc(lockDocument:) func lock(_ sender: Any?) {}
    @objc(unlockDocument:) func unlock(_ sender: Any?) {}
    @objc(revertDocumentToSaved:) func revert(_ sender: Any?) {}
    @objc(browseDocumentVersions:) func browseVersions(_ sender: Any?) {}
    @objc(printDocument:) func printDocument(_ sender: Any?) {}
    @objc(runPageLayout:) func runPageLayout(_ sender: Any?) {}

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool { false }

    /// A panel in front of a document that asks nothing lets the commands pass.
    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) && MainActor.assumeIsolated { SheetGuard.isAsking }
    }
}
