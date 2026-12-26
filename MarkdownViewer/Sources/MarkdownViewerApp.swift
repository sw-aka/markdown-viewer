import SwiftUI
import UniformTypeIdentifiers

@main
enum Main {
    static func main() {
        // Headless rendering skips SwiftUI: DocumentGroup's launch Open panel
        // would otherwise block the main queue.
        if let options = SnapshotRenderer.options(from: CommandLine.arguments) {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            SnapshotRenderer.run(options)
            app.run()
        } else {
            // Launch into the scratch pad instead of DocumentGroup's Open panel.
            UserDefaults.standard.register(defaults: ["NSShowAppCentricOpenPanelInsteadOfUntitledFile": false])
            MarkdownViewerApp.main()
        }
    }
}

struct MarkdownViewerApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        // First scene: opened at launch. Files are optional (File > New / Open).
        Window("Scratch Pad", id: ScratchPadView.windowID) {
            ScratchPadView()
        }
        .defaultSize(width: 1280, height: 820)
        .keyboardShortcut("0", modifiers: .command)

        Settings { UpdateSettingsView() }

        Window("Software Update", id: "software-update") {
            UpdatePopover(updates: UpdateController.shared)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // "Check for Updates…" opens this window, so the Window menu need not.
        .commandsRemoved()

        DocumentGroup(newDocument: MarkdownDocument()) { file in
            DocumentContentView(text: file.$document.text, format: file.$document.format, fileURL: file.fileURL)
        }
        .defaultSize(width: 1280, height: 820)
        // SwiftUI gives ⌘N only to the first scene, which is the scratch pad.
        .keyboardShortcut("n", modifiers: .command)
        .commands {
            // Find, spelling and transformations for the editor. It
            // turns the substitutions off: they would change Markdown.
            TextEditingCommands()
            ScratchPadCommands()
            ViewModeCommands()
            TextSizeCommands()
            PaperCommands()
            UpdateCommands()
            CommandGroup(replacing: .help) {
                Button("Markdown Feature Tour") { FeatureTour.open() }
                Divider()
                Link("Markdown Viewer Website", destination: ProjectLinks.website)
                Link("Report a Problem…", destination: ProjectLinks.problems)
            }
        }
    }
}

struct UpdateCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                openWindow(id: "software-update")
                UpdateController.shared.checkFromMenu()
            }
        }
    }
}

/// An opened file takes the place of an empty launch scratch pad.
private struct DocumentContentView: View {
    @Binding var text: SourceText
    @Binding var format: TextFormat
    let fileURL: URL?
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        ContentView(text: $text, format: $format, baseDirectory: fileURL?.deletingLastPathComponent(), fileURL: fileURL)
            .onAppear(perform: dismissEmptyScratchPad)
            .onChange(of: fileURL) { dismissEmptyScratchPad() }
    }

    private func dismissEmptyScratchPad() {
        // Wait for a real file to open successfully. New untitled documents
        // and a cancelled Open panel should leave the scratch pad alone.
        // One that has something to tell stays, too.
        let pad = ScratchPadStore.shared
        guard !SessionRecovery.shared.isRestoring, fileURL != nil, pad.text.isEmpty, !pad.hasMessage else { return }
        // Nor may it close under a panel, which would then never be answered.
        guard !SessionRecovery.shared.scratchPadHasPanel else { return }
        dismissWindow(id: ScratchPadView.windowID)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        SheetGuard.install()
        FindMenu.install()
        ComposingTextView.endCompositionsBeforeCommands()
        WindowKeys.listen()
        Task {
            await SessionRecovery.shared.restoreIfNeeded()
            UpdateController.shared.launch()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // An update quits the app: the text is in the session snapshot, and a
        // question would hold the update up until it is cancelled.
        if SessionRecovery.shared.installationPrepared { return .terminateNow }
        // The documents have been saved or asked already, without text that was
        // still being composed. SwiftUI hands that over after this event,
        // so the app quits once more then. Nothing may wait for a document here:
        // its last save can still need the main thread.
        if waitsToQuit { return .terminateCancel }
        let gotText = !ComposingTextView.endCompositionsBeforeQuitting().isEmpty
        if gotText, !quitsAgain {
            quitsAgain = true
            waitsToQuit = true
            // Not at once: SwiftUI can need more than one turn of the run loop.
            let again = Timer(timeInterval: 0.2, repeats: false) { _ in
                MainActor.assumeIsolated {
                    self.waitsToQuit = false
                    NSApp.terminate(nil)
                    self.quitsAgain = false
                }
            }
            RunLoop.main.add(again, forMode: .common)
            return .terminateCancel
        }
        return ScratchPadStore.shared.confirmQuit() ? .terminateNow : .terminateCancel
    }

    private var quitsAgain = false
    /// The second try comes in a moment.
    private var waitsToQuit = false

    func applicationWillTerminate(_ notification: Notification) {
        ScratchPadStore.shared.saveNow()
        SessionRecovery.shared.removeBackup()
    }

    /// The scratch pad is the launch window; never add an untitled document.
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }
}

/// File > Save Scratch Pad as File…, which File > Save does there as well.
struct ScratchPadCommands: Commands {
    @FocusedValue(\.canExportScratchPad) private var canExport

    var body: some Commands {
        CommandGroup(before: .saveItem) {
            Button("Save Scratch Pad as File…") { ScratchPadStore.shared.saveAsFile() }
                .disabled(canExport != true)
        }
    }
}

/// View menu items mirroring the segmented control, with ⌘1 / ⌘2 / ⌘3.
struct ViewModeCommands: Commands {
    @FocusedValue(\.viewMode) private var viewMode

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            ViewModePicker(mode: viewMode)
            Divider()
        }
    }
}

extension FocusedValues {
    @Entry var viewMode: ViewMode?
}
