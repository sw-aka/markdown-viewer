import SwiftUI

/// Editor + preview window content, shared by document windows and the
/// scratch pad.
struct ContentView: View {
    @Binding var text: SourceText
    /// How the file is written, for a window that shows one.
    var format: Binding<TextFormat>? = nil
    /// Folder that relative links and images resolve against, if any.
    let baseDirectory: URL?
    var sessionKind: SessionWindowKind = .document
    var fileURL: URL? = nil
    var saveAsFile: (() -> Void)? = nil
    @State private var sessionID = UUID()

    @Environment(\.colorScheme) private var colorScheme
    /// The window's own mode, which macOS restores with it. Empty in a new window.
    @SceneStorage("viewMode") private var storedMode: ViewMode?
    /// Where a new window starts. Kept as state, so that choosing another mode
    /// in one window does not change the windows that are already open.
    @State private var firstMode: ViewMode
    @AppStorage("splitFraction") private var splitFraction: Double = 0.5
    @AppStorage(TextSize.key) private var textScale = 1.0
    @State private var scrollSync = ScrollSync()
    @State private var finder = PreviewFinder()
    @State private var watch = PreviewWatch()
    @State private var savedMark = SavedMark()
    /// Too narrow for the title, the mode names with icons and an update.
    @State private var isCompact = false
    /// The mode chosen with the arrow keys, which keep the focus on the control.
    @State private var arrowKeyMode: ViewMode?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(text: Binding<SourceText>, format: Binding<TextFormat>? = nil, baseDirectory: URL?, sessionKind: SessionWindowKind = .document,
         fileURL: URL? = nil, saveAsFile: (() -> Void)? = nil) {
        _text = text
        self.format = format
        self.baseDirectory = baseDirectory
        self.sessionKind = sessionKind
        self.fileURL = fileURL
        self.saveAsFile = saveAsFile
        _firstMode = State(initialValue: .first(for: sessionKind, isEmpty: text.wrappedValue.isEmpty))
    }

    private var mode: ViewMode { storedMode ?? firstMode }

    private var findScope: PreviewFinder.Scope {
        if UpdateController.shared.isInstalling { return .never }
        return switch mode {
        case .split: .whenFocused
        case .source: .never
        case .preview: .always
        }
    }

    /// For the updater: putting a window back is not a choice to remember.
    private var restoredMode: Binding<ViewMode> {
        Binding(get: { mode }, set: { storedMode = $0 })
    }

    /// For the control, and the View menu does the same: the next new window starts like this.
    private var chosenMode: Binding<ViewMode> {
        Binding(get: { mode }, set: { new, transaction in
            withTransaction(transaction) { storedMode = new }
            new.remember(for: sessionKind)
        })
    }

    private var preview: some View {
        VStack(spacing: 0) {
            if finder.isShown { PreviewFindBar(finder: finder) }
            PreviewWatchBar(watch: watch)
            MarkdownPreview(
                markdown: text,
                baseDirectory: baseDirectory,
                scrollSync: scrollSync,
                syncEnabled: mode == .split,
                textScale: textScale,
                isActive: mode != .source,
                takesFocus: mode == .preview && arrowKeyMode != .preview,
                finder: finder,
                watch: watch
            )
            // Another number is another web view.
            .id(watch.number)
        }
    }

    var body: some View {
        EditorPreviewSplit(mode: mode, fraction: $splitFraction) {
            SourceEditor(
                text: $text,
                format: format,
                scrollSync: scrollSync,
                syncEnabled: mode == .split,
                textScale: textScale,
                isActive: mode != .preview,
                takesFocus: mode == .source && arrowKeyMode != .source
            )
        } trailing: {
            preview
        }
        .disabled(UpdateController.shared.isInstalling)
        .allowsHitTesting(!UpdateController.shared.isInstalling)
        .background {
            SessionWindowAnchor(id: sessionID, kind: sessionKind, fileURL: fileURL,
                                text: $text, format: format, mode: restoredMode, fraction: $splitFraction)
                .frame(width: 0, height: 0)
        }
        .background { TextSizeKey().frame(width: 0, height: 0).accessibilityHidden(true) }
        .frame(minWidth: 640, minHeight: 400)
        .onGeometryChange(for: Bool.self) { $0.size.width < 800 } action: { isCompact = $0 }
        // Otherwise a window whose mode was never changed would come back in
        // the mode that was used last elsewhere.
        .onAppear { if storedMode == nil { storedMode = firstMode } }
        .onChange(of: text) {
            watch.isStopped = false
            if let format { savedMark.textChanged(in: sessionID, format: format) }
        }
        .onChange(of: format?.wrappedValue) { if let format { savedMark.textChanged(in: sessionID, format: format) } }
        .onChange(of: mode) { if mode != arrowKeyMode { arrowKeyMode = nil } }
        .onChange(of: findScope, initial: true) {
            finder.scope = findScope
            if mode == .source { finder.close(returnsFocus: false) }
        }
        // WebKit repaints asynchronously while the split animates. Keep the
        // exposed area the same color as the renderer until its tiles arrive.
        .background(colorScheme == .dark
            ? Color(red: 13 / 255, green: 17 / 255, blue: 23 / 255)
            : Color.white)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 14) {
                    UpdateToolbarItem(isCompact: isCompact)
                    if let saveAsFile {
                        Button(action: saveAsFile) {
                            // Account for the symbol's optical padding inside the circle.
                            Image(systemName: "square.and.arrow.down")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 16, height: 16)
                                .offset(y: -1)
                                .frame(width: 28, height: 28)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .accessibilityLabel("Save as File…")
                        .help("Save the scratch pad as a Markdown file")
                    }
                }
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .principal) {
                GlassSegmentedControl(
                    selection: chosenMode.animation(ViewMode.animation(reduceMotion: reduceMotion)),
                    segments: ViewMode.allCases.map { .init(value: $0, title: $0.title, systemImage: $0.systemImage) },
                    showsIcons: !isCompact,
                    segmentWidth: isCompact ? 86 : 118,
                    willSelectWithArrowKey: { arrowKeyMode = $0 }
                )
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .focusedSceneValue(\.viewMode, mode)
        // Only an identifier: the text would update the menus with every key.
        .focusedSceneValue(\.printableSession, UpdateController.shared.isInstalling ? nil : sessionID)
    }
}
