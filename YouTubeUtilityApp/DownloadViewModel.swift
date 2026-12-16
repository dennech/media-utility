import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class DownloadViewModel: ObservableObject {
    @Published var urlText = ""
    @Published var selectedMode: DownloadMode {
        didSet {
            defaults.set(selectedMode.rawValue, forKey: DefaultsKey.selectedMode)
        }
    }
    @Published var videoCompressionPreset: VideoCompressionPreset {
        didSet {
            defaults.set(videoCompressionPreset.rawValue, forKey: DefaultsKey.videoCompressionPreset)
        }
    }
    @Published var preserveOriginalWhenPossible: Bool {
        didSet {
            defaults.set(preserveOriginalWhenPossible, forKey: DefaultsKey.preserveOriginalWhenPossible)
        }
    }
    @Published var status = DownloadStatus.idle
    @Published var updateState: YtDlpUpdateState = .unavailable(localVersion: nil)
    @Published var toolchainStatusText = "Checking toolchain trust..."
    @Published var isWorking = false
    @Published var downloadProgress: Double?
    @Published var processingProgress: Double?
    @Published var lastSavedURL: URL?

    private let coordinator = DownloadCoordinator()
    private let updateCoordinator = YtDlpUpdateCoordinator()
    private let defaults = UserDefaults.standard

    private enum DefaultsKey {
        static let selectedMode = "YouTubeUtilityApp.selectedMode"
        static let videoCompressionPreset = "MediaUtility.videoCompressionPreset"
        static let preserveOriginalWhenPossible = "MediaUtility.preserveOriginalWhenPossible"
    }

    init() {
        let storedMode = defaults.string(forKey: DefaultsKey.selectedMode)
        let storedPreset = defaults.string(forKey: DefaultsKey.videoCompressionPreset)
        self.selectedMode = DownloadMode(rawValue: storedMode ?? "") ?? .videoMov
        self.videoCompressionPreset = VideoCompressionPreset(rawValue: storedPreset ?? "") ?? .high
        if defaults.object(forKey: DefaultsKey.preserveOriginalWhenPossible) == nil {
            self.preserveOriginalWhenPossible = true
        } else {
            self.preserveOriginalWhenPossible = defaults.bool(forKey: DefaultsKey.preserveOriginalWhenPossible)
        }
        coordinator.cleanupTemporaryWorkspaces()
        Task {
            await refreshUpdateState()
        }
    }

    private var requestID = UUID()
    private var downloadTask: Task<Void, Never>?
    var canStartDownload: Bool { !isWorking }
    var requiresTerminationConfirmation: Bool { isWorking }

    var videoOutputSettings: VideoOutputSettings {
        VideoOutputSettings(
            preset: videoCompressionPreset,
            preserveOriginalWhenPossible: preserveOriginalWhenPossible
        )
    }

    func startDownload() {
        startDownload(withCookies: false)
    }

    func startDownloadWithCookies() {
        startDownload(withCookies: true)
    }

    private func startDownload(withCookies: Bool) {
        guard canStartDownload else { return }

        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            status = .failure("Enter a valid media link to get started.")
            return
        }

        isWorking = true
        requestID = UUID()
        coordinator.startRequest()
        downloadTask = Task {
            await runDownload(with: trimmed, withCookies: withCookies)
        }
    }

    func openLastSaved() {
        guard let lastSavedURL else { return }
        NSWorkspace.shared.open(lastSavedURL)
    }

    func revealLastSaved() {
        guard let lastSavedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastSavedURL])
    }

    func cancelCurrentOperation() {
        guard isWorking else { return }
        status = .progress("Canceling…")
        let processes = coordinator.requestCancellation()
        Task.detached { ProcessTreeTerminator.cancel(processes: processes) }
    }

    func cancelCurrentOperationForTermination() async {
        cancelCurrentOperation()
        await downloadTask?.value
    }

    private enum SessionRequest {
        case manual
        case retry(AuthChallenge)
    }

    private func runDownload(with urlString: String, withCookies: Bool) async {
        lastSavedURL = nil
        resetProgress()
        var requestURL = urlString
        var cookieAccessMode: CookieAccessMode = .anonymous
        let request = requestID
        var destination: SaveDestination?
        var cookieWorkspace: URL?
        var sessionAttempts = 0
        var sessionRequest: SessionRequest? = withCookies ? .manual : nil
        var retryingWithoutSession = false
        let progress: @Sendable (OperationUpdate) -> Void = { [weak self] update in
            Task { @MainActor in
                guard let self, self.isWorking, self.requestID == request else { return }
                self.apply(update)
            }
        }

        defer {
            if let cookieWorkspace { try? FileManager.default.removeItem(at: cookieWorkspace) }
            downloadTask = nil
            isWorking = false
        }

        while true {
            status = .progress(retryingWithoutSession ? "Retrying without your site session…" : "Checking installed tools...")

            do {
                try coordinator.throwIfCancellationRequested()
                try coordinator.prepareWorkspaceForNewOperation()
                if let pending = sessionRequest {
                    let site: URL
                    let explanation: String?
                    switch pending {
                    case .manual:
                        site = try await coordinator.resolveMediaURL(requestURL, progress: progress)
                        explanation = nil
                    case .retry(let challenge):
                        site = challenge.requestURL
                        explanation = challenge.promptMessage
                    }
                    guard site.scheme?.lowercased() == "https" else { throw DownloadError.insecureSession }
                    try coordinator.throwIfCancellationRequested()
                    if let previous = cookieWorkspace { try FileManager.default.removeItem(at: previous) }
                    let workspace = try coordinator.createTemporaryWorkspace()
                    cookieWorkspace = workspace
                    status = .progress("Waiting for site approval…")
                    guard let session = try await SiteSignIn.authorize(site, in: workspace, coordinator: coordinator,
                            renew: sessionAttempts > 0, explanation: explanation) else {
                        status = .note("Canceled.")
                        return
                    }
                    requestURL = site.absoluteString
                    cookieAccessMode = .cookiesFile(session)
                    sessionAttempts += 1
                    sessionRequest = nil
                }
                let prepared = try await coordinator.prepareDownload(
                    urlString: requestURL,
                    cookieAccessMode: cookieAccessMode,
                    progress: progress
                )
                try coordinator.throwIfCancellationRequested()

                let requestedMode = selectedMode
                let effectiveMode = prepared.resolvedMode(for: requestedMode)
                if effectiveMode != requestedMode {
                    status = .progress(prepared.autoSwitchMessage)
                }

                if destination?.url.pathExtension.lowercased() != effectiveMode.fileExtension {
                    let suggestedName = "\(prepared.suggestedBaseName).\(effectiveMode.fileExtension)"
                    guard let saveURL = presentSavePanel(suggestedName: suggestedName, mode: effectiveMode) else {
                        resetProgress()
                        status = .note(DownloadError.cancelled.localizedDescription)
                        return
                    }
                    destination = try SaveDestination(saveURL)
                    coordinator.rememberLastDirectory(saveURL.deletingLastPathComponent())
                }

                if cookieAccessMode != .anonymous {
                    let serviceLabel = prepared.service == .generic ? (prepared.requestURL.host ?? "this source") : prepared.service.displayName
                    status = .progress("Downloading from \(serviceLabel) with your site session…")
                } else {
                    status = .progress(initialPhaseDescription(for: effectiveMode))
                }

                guard let destination else { return }
                let finalURL = try await coordinator.performDownload(
                    prepared: prepared,
                    mode: effectiveMode,
                    videoSettings: videoOutputSettings,
                    destination: destination,
                    progress: progress
                )

                lastSavedURL = finalURL
                resetProgress()
                status = .success(fileName: finalURL.lastPathComponent)
                return
            } catch let error as DownloadError {
                resetProgress()
                // Download already tried public access. Only an explicit session-first request
                // can fall back, and it must restart with fresh metadata and no session files.
                if withCookies, !retryingWithoutSession, error.permitsAnonymousRetry(for: requestURL),
                   let workspace = cookieWorkspace {
                    do {
                        try FileManager.default.removeItem(at: workspace)
                    } catch {
                        status = .failure("Couldn’t clear the temporary session. Download stopped.")
                        return
                    }
                    cookieWorkspace = nil
                    cookieAccessMode = .anonymous
                    retryingWithoutSession = true
                    continue
                }
                if case let .authenticationRequired(challenge) = error {
                    guard !retryingWithoutSession, sessionAttempts < 2 else {
                        status = .failure("The site still requires verification. Check that the signed-in account can play this link.")
                        return
                    }
                    sessionRequest = .retry(challenge)
                    continue
                }

                if case .interrupted = error {
                    status = .note(error.localizedDescription)
                } else {
                    status = .failure(error.localizedDescription)
                }
                return
            } catch {
                resetProgress()
                status = .failure((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                return
            }
        }
    }

    private func refreshUpdateState(forceNetwork: Bool = false) async {
        do {
            let toolchain = try await ToolchainLocator.locate()
            toolchainStatusText = toolchain.trustState.statusText
            updateState = .checking(localVersion: toolchain.ytDlpVersion)
            updateState = await updateCoordinator.refreshState(using: toolchain, forceNetwork: forceNetwork)
        } catch {
            toolchainStatusText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            updateState = .unavailable(localVersion: nil)
        }
    }

    private func apply(_ update: OperationUpdate) {
        status = .progress(update.message)
        if let downloadFraction = update.downloadFraction {
            downloadProgress = downloadFraction
        }
        if let processingFraction = update.processingFraction {
            processingProgress = processingFraction
        }
    }

    private func resetProgress() {
        downloadProgress = nil
        processingProgress = nil
    }

    private func initialPhaseDescription(for mode: DownloadMode) -> String {
        switch mode {
        case .videoMov:
            return videoOutputSettings.processingMessage
        case .audioWav:
            return mode.phaseDescription
        }
    }

    private func presentSavePanel(suggestedName: String, mode: DownloadMode) -> URL? {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = suggestedName
        panel.title = "Save \(mode == .videoMov ? "Video" : "Audio")"
        panel.prompt = "Save"

        if let type = UTType(filenameExtension: mode.fileExtension) {
            panel.allowedContentTypes = [type]
        }

        if let directoryURL = coordinator.lastDirectoryURL() {
            panel.directoryURL = directoryURL
        }

        let response = panel.runModal()
        return response == .OK ? panel.url : nil
    }
}
