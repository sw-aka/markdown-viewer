import AppKit
import Sparkle
import SwiftUI

@Observable
final class UpdateController: NSObject {
    static let shared = UpdateController()

    enum Phase: Equatable {
        case idle, checking, available, upToDate, downloading, extracting, readyToInstall, installing, failed
    }
    var phase: Phase = .idle
    var release: UpdateRelease?
    var message = ""
    /// Why a downloaded update is still waiting, shown next to the install button.
    var notice = ""
    var downloaded: UInt64 = 0
    var expected: UInt64 = 0
    var extractionProgress = 0.0
    var lastChecked: Date?
    var automaticChecks: Bool {
        didSet { UserDefaults.standard.set(automaticChecks, forKey: "checkForUpdatesOnLaunch") }
    }
    var channel: UpdateChannel {
        didSet {
            UserDefaults.standard.set(channel.rawValue, forKey: "updateChannel")
            guard !isBusy, !hasPendingDownload else { return }
            checkTask?.cancel()
            release = nil
            phase = .idle
            if channel != oldValue { check() }
        }
    }
    var progress: Double? {
        if phase == .extracting { return extractionProgress }
        guard phase == .downloading, expected > 0 else { return nil }
        return min(1, Double(downloaded) / Double(expected))
    }
    var isBusy: Bool { [.checking, .downloading, .extracting, .installing].contains(phase) }
    var hasPendingDownload: Bool { [.downloading, .extracting, .readyToInstall, .installing].contains(phase) }
    var showsToolbarStatus: Bool { hasUpdate || hasPendingDownload || (phase == .failed && release != nil) }
    var isInstalling: Bool { phase == .installing }
    var hasUpdate: Bool { release != nil && phase == .available }
    var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0" }
    var repository: String { Bundle.main.object(forInfoDictionaryKey: "MDVUpdateRepository") as? String ?? "sw-aka/markdown-viewer" }
    var buildChannel: String { Bundle.main.object(forInfoDictionaryKey: "MDVBuildChannel") as? String ?? "stable" }

    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var updater: SPUUpdater?
    /// Callbacks from any other driver belong to a download that was given up.
    @ObservationIgnored var driver: UpdateUserDriver?
    @ObservationIgnored private var didLaunch = false

    override private init() {
        let defaults = UserDefaults.standard
        automaticChecks = defaults.object(forKey: "checkForUpdatesOnLaunch") as? Bool ?? true
        let initialChannel = defaults.string(forKey: "updateChannel")
            ?? (Bundle.main.object(forInfoDictionaryKey: "MDVBuildChannel") as? String ?? "stable")
        channel = UpdateChannel(rawValue: initialChannel) ?? .stable
        super.init()
        // A Development installation may later receive a Stable build. Keep
        // its selected channel rather than replacing it with the new default.
        if defaults.string(forKey: "updateChannel") == nil {
            defaults.set(channel.rawValue, forKey: "updateChannel")
        }
    }

    func launch() {
        guard !didLaunch else { return }
        didLaunch = true
        if automaticChecks { check() }
    }

    func checkFromMenu() {
        // Nobody needs the same answer twice, but a day later there may be another.
        if hasUpdate, let lastChecked, lastChecked.timeIntervalSinceNow > -86_400 { return }
        check()
    }

    private var testBase: URL? {
        #if DEBUG
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--update-test-server"), args.indices.contains(index + 1),
           let url = URL(string: args[index + 1]), url.scheme == "http", url.host == "127.0.0.1" { return url }
        #endif
        return nil
    }

    func check() {
        guard !isBusy, !hasPendingDownload else { return }
        phase = .checking
        release = nil
        message = "Checking for updates…"
        let selectedChannel = channel
        let repository = repository
        let base = testBase ?? URL(string: "https://api.github.com")!
        let assetBase = testBase
        checkTask = Task { [weak self] in
            do {
                guard repository.split(separator: "/").count == 2,
                      repository.allSatisfy({ $0.isLetter || $0.isNumber || "-._/".contains($0) }) else {
                    throw UpdateError.configuration("The update repository is not configured.")
                }
                var releases: [GitHubRelease] = []
                // Stable uses GitHub's stable-only endpoint; Development also
                // considers the latest Stable release when newer than previews.
                let endpoints = selectedChannel == .stable
                    ? ["repos/\(repository)/releases/latest"]
                    : ["repos/\(repository)/releases?per_page=100", "repos/\(repository)/releases/latest"]
                for endpoint in endpoints {
                    try Task.checkCancellation()
                    let url = URL(string: endpoint, relativeTo: base.appending(path: "/"))!.absoluteURL
                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
                    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                    request.setValue("MarkdownViewer/\(self?.currentVersion ?? "0")", forHTTPHeaderField: "User-Agent")
                    let (data, response) = try await URLSession.shared.data(for: request)
                    guard let http = response as? HTTPURLResponse else { throw UpdateError.network }
                    if http.statusCode == 404 && endpoint.hasSuffix("/latest") { continue }
                    guard http.statusCode == 200 else {
                        throw UpdateError.configuration(http.statusCode == 403 || http.statusCode == 429
                            ? "GitHub is limiting update checks. Please try again later."
                            : "GitHub releases are not available (HTTP \(http.statusCode)).")
                    }
                    if endpoint.hasSuffix("/latest") { releases.append(try JSONDecoder().decode(GitHubRelease.self, from: data)) }
                    else { releases += try JSONDecoder().decode([GitHubRelease].self, from: data) }
                }
                try Task.checkCancellation()
                guard let self else { return }
                let current = AppVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0.1.0")
                    ?? AppVersion(currentVersion)!
                let candidate = releases.compactMap { $0.candidate(repository: repository, channel: selectedChannel, assetBase: assetBase) }
                    .filter { AppVersion($0.version)! > current }
                    .max { AppVersion($0.version)! < AppVersion($1.version)! }
                if candidate == nil, let newest = releases.compactMap({ $0.version(for: selectedChannel) }).max(), newest > current {
                    let number = newest.components.map(String.init).joined(separator: ".")
                    throw UpdateError.configuration("Version \(number) is out, but this app cannot download it. Please get it from the website.")
                }
                lastChecked = Date()
                release = candidate
                phase = candidate == nil ? .upToDate : .available
                message = candidate == nil ? "No updates available." : "Update available"
            } catch is CancellationError {
                // Changing channel invalidates the previous result.
            } catch {
                guard let self, !Task.isCancelled else { return }
                fail(error)
            }
        }
    }

    func download() {
        guard phase == .available, release != nil else { return }
        guard let publicKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: publicKey)?.count == 32 else {
            fail("This copy cannot update itself. Download the latest version from the website.")
            return
        }
        let userDriver = UpdateUserDriver(controller: self)
        let sparkle = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: userDriver, delegate: self)
        driver = userDriver
        updater = sparkle
        downloaded = 0
        expected = 0
        extractionProgress = 0
        notice = ""
        phase = .downloading
        message = "Preparing download…"
        do {
            try sparkle.start()
            sparkle.checkForUpdates()
        } catch { fail(error) }
    }

    func installAndRestart() {
        guard phase == .readyToInstall else { return }
        // macOS refuses to quit an app that is showing a dialog or a sheet.
        guard NSApplication.shared.modalWindow == nil,
              !NSApplication.shared.windows.contains(where: { $0.attachedSheet != nil }) else {
            notice = "Close the open dialog first, then install the update."
            return
        }
        driver?.confirmInstallation()
    }

    func cancelDownload() {
        guard phase == .downloading else { return }
        let cancelled = driver
        // Sparkle may not have offered a way to cancel yet. The driver then
        // stops at its next callback, because it is no longer the current one.
        driver = nil
        cancelled?.cancel?()
        phase = release == nil ? .idle : .available
        message = "Download cancelled."
    }

    /// The update waits for another attempt and editing continues.
    func keepWaiting(_ reason: String) {
        SessionRecovery.shared.cancelInstallation()
        phase = .readyToInstall
        message = "Ready to install"
        notice = reason
    }

    /// Sparkle ended the session, for example because the administrator
    /// password was not entered. Nothing was installed.
    func updateSessionEnded() {
        driver = nil
        SessionRecovery.shared.cancelInstallation()
        guard hasPendingDownload else { return }
        phase = release == nil ? .idle : .available
        message = ""
    }

    /// Sparkle keeps what to do about an error apart from the error, for
    /// example when the app runs from Downloads or a disk image.
    func fail(_ error: any Error) {
        let wayOut = (error as NSError).localizedRecoverySuggestion
        fail([error.localizedDescription, wayOut].compactMap { $0 }.joined(separator: " "))
    }

    func fail(_ text: String) {
        driver?.cancelPendingInstallation()
        phase = .failed
        message = text
        SessionRecovery.shared.cancelInstallation()
    }
}

extension UpdateController: SPUUpdaterDelegate {
    func feedURLString(for updater: SPUUpdater) -> String? { release?.feedURL.absoluteString }
}

private enum UpdateError: LocalizedError {
    case configuration(String), network
    var errorDescription: String? {
        switch self {
        case .configuration(let message): message
        case .network: "Could not connect to GitHub. Check your connection and try again."
        }
    }
}

final class UpdateUserDriver: NSObject, SPUUserDriver {
    weak var controller: UpdateController?
    var cancel: (() -> Void)?
    /// How long quitting may take before the windows are unlocked again.
    var quitTimeout = Duration.seconds(10)
    private var installationChoice: CheckedContinuation<SPUUserUpdateChoice, Never>?
    private var askToQuitAgain: (() -> Void)?
    private var quitWatch: Task<Void, Never>?

    init(controller: UpdateController) { self.controller = controller }

    /// The controller, unless it has moved on to another download.
    private var current: UpdateController? { controller?.driver === self ? controller : nil }

    func confirmInstallation() {
        if let choice = installationChoice {
            installationChoice = nil
            choice.resume(returning: .install)
        } else {
            // The installer was already told to go on. It waits for the app to
            // quit, or will ask for that as soon as it has started.
            Task {
                guard await saveSession() else { return }
                watchForRefusedQuit()
                askToQuitAgain?()
            }
        }
    }

    func cancelPendingInstallation() {
        let choice = installationChoice
        installationChoice = nil
        choice?.resume(returning: .skip)
    }

    private func saveSession() async -> Bool {
        guard let controller = current, controller.phase == .readyToInstall else { return false }
        controller.phase = .installing
        controller.notice = ""
        controller.message = "Saving your windows and restarting…"
        do {
            try await SessionRecovery.shared.prepareForInstallation()
            return current?.phase == .installing
        } catch {
            if current?.phase == .installing {
                controller.keepWaiting("Your windows could not be saved, so the update was not installed. \(error.localizedDescription)")
            }
            return false
        }
    }

    private func watchForRefusedQuit() {
        quitWatch?.cancel()
        quitWatch = Task { [weak self, quitTimeout] in
            // Time asleep does not count, or waking up would end the wait.
            try? await Task.sleep(for: quitTimeout, clock: .suspending)
            guard !Task.isCancelled, let controller = self?.current, controller.phase == .installing else { return }
            controller.keepWaiting("Markdown Viewer could not quit. Close any open dialogs, then try again.")
        }
    }

    func show(_ request: SPUUpdatePermissionRequest) async -> SUUpdatePermissionResponse {
        SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false)
    }
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        guard current != nil else { return cancellation() }
        cancel = cancellation
    }
    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState) async -> SPUUserUpdateChoice {
        await choice(version: appcastItem.versionString, informationOnly: appcastItem.isInformationOnlyUpdate, stage: state.stage)
    }
    func choice(version: String, informationOnly: Bool, stage: SPUUserUpdateStage) async -> SPUUserUpdateChoice {
        // Skipping is what stops an installer that is already waiting.
        let refusal: SPUUserUpdateChoice = stage == .installing ? .skip : .dismiss
        guard let controller = current else { return refusal }
        guard let release = controller.release, version == release.version, !informationOnly else {
            controller.fail(stage == .installing
                ? "An earlier update was still waiting to be installed. It was removed. Please try again."
                : "The update feed does not match the selected release.")
            return refusal
        }
        // An installer from an earlier attempt goes on as soon as it is told
        // to, so ask first, as for a new download.
        return stage == .installing ? await showReadyToInstallAndRelaunch() : .install
    }
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}
    func showUpdateNotFoundWithError(_ error: any Error) async { current?.fail(error) }
    func showUpdaterError(_ error: any Error) async { current?.fail(error) }
    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        guard let controller = current else { return cancellation() }
        cancel = cancellation
        controller.phase = .downloading
        controller.message = "Downloading update…"
    }
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) { current?.expected = expectedContentLength }
    func showDownloadDidReceiveData(ofLength length: UInt64) { current?.downloaded += length }
    func showDownloadDidStartExtractingUpdate() {
        cancel = nil
        current?.phase = .extracting
        current?.message = "Verifying and preparing update…"
    }
    func showExtractionReceivedProgress(_ progress: Double) { current?.extractionProgress = min(1, max(0, progress)) }
    func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice {
        guard let controller = current else { return .skip }
        cancel = nil
        controller.notice = ""
        // Keep editing available and capture the session only after confirmation.
        while current != nil {
            let choice = await withCheckedContinuation { continuation in
                installationChoice = continuation
                controller.phase = .readyToInstall
                controller.message = "Ready to install"
            }
            guard choice == .install else { return .skip }
            if await saveSession() {
                watchForRefusedQuit()
                return .install
            }
            // Saving failed. The update stays available for another attempt.
            guard current?.phase == .readyToInstall else { return .skip }
        }
        return .skip
    }
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        askToQuitAgain = retryTerminatingApplication
    }
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool) async {}
    func dismissUpdateInstallation() {
        cancelPendingInstallation()
        quitWatch?.cancel()
        askToQuitAgain = nil
        current?.updateSessionEnded()
    }
}
