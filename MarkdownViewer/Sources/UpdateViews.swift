import SwiftUI

struct UpdateToolbarItem: View {
    /// Shows only the icon.
    var isCompact = false
    @State private var updates = UpdateController.shared
    @State private var isPresented = false

    var body: some View {
        if updates.showsToolbarStatus || isPresented {
            Button { isPresented.toggle() } label: {
                HStack(spacing: 7) {
                    ZStack {
                        if updates.phase == .downloading || updates.phase == .extracting {
                            Circle().stroke(.secondary.opacity(0.25), lineWidth: 1.5)
                            if let progress = updates.progress {
                                Circle().trim(from: 0, to: progress)
                                    .stroke(.primary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                            } else {
                                ProgressView().controlSize(.mini)
                            }
                        } else {
                            Image(systemName: "arrow.up.circle").font(.system(size: 16))
                        }
                    }
                    .frame(width: 16, height: 16)
                    if !isCompact {
                        ZStack(alignment: .leading) {
                            // The width of the longest progress text, so that
                            // the item does not grow with the number.
                            if updates.phase == .downloading { Text("Downloading 100%").hidden() }
                            Text(status)
                        }
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                    }
                }
                .padding(.horizontal, isCompact ? 6 : 10)
                .frame(height: 28)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityLabel("Software Update")
            .accessibilityValue(updates.phase == .idle ? "" : status)
            .help(isCompact ? status : "Application updates")
            .popover(isPresented: $isPresented, arrowEdge: .bottom) { UpdatePopover(updates: updates) }
        }
    }

    private var status: String { updates.status }
}

extension UpdateController {
    /// The phase in a few words.
    var status: String {
        switch phase {
        case .readyToInstall: "Ready to install"
        case .downloading:
            if let progress { "Downloading \(Int(progress * 100))%" }
            else { "Downloading…" }
        case .extracting: "Preparing update…"
        case .installing: "Installing…"
        case .failed: checkFailed ? "Check failed" : "Update failed"
        case .checking: "Checking…"
        case .upToDate: "Up to date"
        case .idle: "Software Update"
        case .available: "Update available"
        }
    }
}

extension UpdateController {
    /// A check forgets the last release before it starts, and only a release
    /// that was found can be downloaded.
    var checkFailed: Bool { phase == .failed && release == nil }
}

private extension Text {
    /// Uses as many lines as the text needs. A popover otherwise cuts it.
    func wrapping() -> some View { fixedSize(horizontal: false, vertical: true) }
}

/// Long notes scroll with the arrow keys too: a scroll view of its own takes no keys.
struct ReleaseNotesView: View {
    let notes: String
    @State private var position = ScrollPosition()
    @State private var offset: CGFloat = 0
    @State private var isLong = false
    var body: some View {
        ScrollView { Text(notes).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGFloat.self, of: \.contentOffset.y) { offset = $1 }
            .onScrollGeometryChange(for: Bool.self, of: { $0.contentSize.height > $0.containerSize.height }) { isLong = $1 }
            .focusable(isLong)
            .onMoveCommand { direction in
                switch direction {
                case .up: position.scrollTo(y: max(0, offset - 40))
                case .down: position.scrollTo(y: offset + 40)
                default: break
                }
            }
            .frame(maxHeight: 130)
    }
}

struct UpdatePopover: View {
    @Bindable var updates: UpdateController
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Software Update").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Text(updates.channel.title).font(.caption).foregroundStyle(.secondary)
            }
            switch updates.phase {
            case .idle:
                Text("Look for a newer version of Markdown Viewer.").wrapping()
                Button("Check for Updates", action: updates.check)
            case .checking:
                HStack { ProgressView().controlSize(.small); Text("Checking for updates…") }
            case .available:
                if let release = updates.release {
                    Text("Markdown Viewer \(release.version)").font(.title3.bold())
                    Text("\(release.channel.title) update available").foregroundStyle(.secondary)
                    if !release.notes.isEmpty {
                        ReleaseNotesView(notes: release.notes)
                    }
                    Button("Download Update", action: updates.download)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    Text("Download now and install when you’re ready.")
                        .font(.caption).foregroundStyle(.secondary).wrapping()
                }
            case .upToDate:
                Label("No updates available", systemImage: "checkmark.circle")
                Text("You’re using Markdown Viewer \(updates.currentVersion).").foregroundStyle(.secondary).wrapping()
            case .downloading, .extracting:
                Text(updates.message).wrapping()
                Group {
                    if let progress = updates.progress { ProgressView(value: progress) }
                    else { ProgressView() }
                }
                .accessibilityLabel(updates.message)
                if updates.phase == .downloading {
                    HStack {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: updates.downloaded), countStyle: .file))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel", action: updates.cancelDownload)
                    }
                }
                Text("You can keep writing while the update is prepared.").font(.caption).foregroundStyle(.secondary).wrapping()
            case .readyToInstall:
                Text("Ready to install").font(.title3.bold())
                if let release = updates.release {
                    Text("Version \(release.version) has been downloaded.").foregroundStyle(.secondary).wrapping()
                }
                Text("Installing restarts Markdown Viewer. Your windows and unsaved work will be restored.")
                    .font(.callout).foregroundStyle(.secondary).wrapping()
                if !updates.notice.isEmpty {
                    Label(updates.notice, systemImage: "exclamationmark.circle")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                Button("Install and Restart", action: updates.installAndRestart)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                Text("If you quit instead, the update is installed after the app closes.")
                    .font(.caption).foregroundStyle(.secondary).wrapping()
            case .installing:
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(updates.message).wrapping()
            case .failed:
                Label(updates.checkFailed ? "Couldn’t check for updates" : "Couldn’t update", systemImage: "exclamationmark.circle")
                Text(updates.message).font(.callout).foregroundStyle(.secondary).wrapping()
                Button("Try Again", action: updates.check)
            }
            Divider()
            HStack {
                Text("Current version: \(updates.currentVersion)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                SettingsLink { Image(systemName: "gearshape") }.accessibilityLabel("Update settings").help("Update settings")
            }
        }
        .padding(20)
        .frame(width: 330)
        // The content changes under the VoiceOver cursor.
        .onChange(of: updates.phase) { AccessibilityNotification.Announcement(updates.status).post() }
    }
}

struct UpdateSettingsView: View {
    @State private var updates = UpdateController.shared
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Form {
            Section("Updates") {
                Picker("Release channel", selection: $updates.channel) {
                    ForEach(UpdateChannel.allCases) { channel in Text(channel.title).tag(channel) }
                }
                .disabled(updates.isBusy || updates.hasPendingDownload)
                Toggle("Check for updates on launch", isOn: $updates.automaticChecks)
                Text(updates.channel == .stable
                     ? "Stable checks for newer Stable releases. Switching channels never installs an older version."
                     : "Development includes preview builds and newer Stable releases.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Check for Updates…") {
                    openWindow(id: "software-update")
                    updates.checkFromMenu()
                }
            }
            Section {
                LabeledContent("Version", value: updates.currentVersion)
                LabeledContent("Build", value: updates.buildChannel.capitalized)
                if let date = updates.lastChecked { LabeledContent("Last checked", value: date.formatted()) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 470, height: 320)
        .padding()
    }
}
