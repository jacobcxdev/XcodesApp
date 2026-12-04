import Foundation
import XcodesKit
import OSLog
import Path
import Version

struct InstalledPlatformRuntime: Identifiable, Hashable {
    let runtime: DownloadableRuntime
    let installedRuntimeUUID: String

    var id: String { installedRuntimeUUID }
}

extension AppState {
    func updateDownloadableRuntimes() {
        downloadableRuntimesTask?.cancel()
        let taskID = UUID()
        downloadableRuntimesTaskID = taskID
        downloadableRuntimesTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.downloadableRuntimesTaskID == taskID {
                    self.downloadableRuntimesTask = nil
                    self.downloadableRuntimesTaskID = nil
                }
            }
            do {
                var store = self.runtimeListStore
                let runtimes = try await store.updateDownloadableRuntimes()
                try Task.checkCancellation()

                self.downloadableRuntimes = runtimes
            } catch is CancellationError {
            } catch {
                Logger.appState.error("Error downloading runtimes: \(error.localizedDescription)")
            }
        }
    }

    func updateInstalledRuntimes() {
        installedRuntimesTask?.cancel()
        let taskID = UUID()
        installedRuntimesTaskID = taskID
        installedRuntimesTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.installedRuntimesTaskID == taskID {
                    self.installedRuntimesTask = nil
                    self.installedRuntimesTaskID = nil
                }
            }
            do {
                Logger.appState.info("Loading Installed runtimes")
                try await self.refreshInstalledRuntimes()
            } catch is CancellationError {
            } catch {
                Logger.appState.error("Error loading installed runtimes: \(error.localizedDescription)")
            }
        }
    }

    func refreshInstalledRuntimes() async throws {
        try Task.checkCancellation()
        let refreshID = UUID()
        installedRuntimesRefreshID = refreshID
        isRefreshingInstalledRuntimes = true
        installedRuntimesError = nil
        defer {
            if installedRuntimesRefreshID == refreshID {
                installedRuntimesRefreshID = nil
                isRefreshingInstalledRuntimes = false
            }
        }

        do {
            let runtimes = try await runtimeService.installedRuntimes()
            try Task.checkCancellation()
            guard installedRuntimesRefreshID == refreshID else { return }
            installedRuntimes = runtimes.map(CoreSimulatorImage.init)
        } catch {
            if installedRuntimesRefreshID == refreshID,
               !Task.isCancelled,
               !(error is CancellationError) {
                installedRuntimesError = error
            }
            throw error
        }
    }

    func downloadRuntime(runtime: DownloadableRuntime) {
        do {
            let method = try RuntimeInstallPolicy().installMethod(
                for: runtime,
                selectedXcodeVersion: allXcodes.first(where: { $0.selected })?.version
            )

            switch method {
            case .archive:
                downloadRuntimeViaArchive(runtime: runtime)
            case let .xcodebuild(architecture):
                downloadRuntimeViaXcodeBuild(runtime: runtime, architecture: architecture)
            }
        } catch {
            presentRuntimeInstallPolicyError(error)
        }
    }

    private func presentRuntimeInstallPolicyError(_ error: Error) {
        Logger.appState.error("Trying to download a runtime we can't download: \(error.localizedDescription)")

        if let error = error as? RuntimeInstallPolicyError {
            switch error {
            case .noSelectedXcode:
                presentedAlert = .generic(title: localizeString("RuntimeInstallError"), message: localizeString("RuntimeNeedsActiveXcode"))
            case .xcode16_1OrGreaterRequired:
                presentedAlert = .generic(title: localizeString("RuntimeInstallError"), message: localizeString("Alert.Install.Error.Need.Xcode16.1"))
            case .xcode26OrGreaterRequired:
                presentedAlert = .generic(title: localizeString("RuntimeInstallError"), message: localizeString("Alert.Install.Error.Need.Xcode26"))
            }
        } else {
            presentedAlert = .generic(title: localizeString("RuntimeInstallError"), message: error.legibleLocalizedDescription)
        }
    }

    func downloadRuntimeViaXcodeBuild(runtime: DownloadableRuntime, architecture: String? = nil) {
        runtimeTasks[runtime.identifier]?.cancel()
        let runtimeTaskID = UUID()
        runtimeTaskIDs[runtime.identifier] = runtimeTaskID
        runtimeTasks[runtime.identifier] = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer {
                if self.runtimeTaskIDs[runtime.identifier] == runtimeTaskID {
                    self.runtimeTasks[runtime.identifier] = nil
                    self.runtimeTaskIDs[runtime.identifier] = nil
                }
            }
            do {
                try await RuntimeXcodebuildInstallService(download: Current.shell.downloadRuntime).downloadAndInstall(
                    runtime: runtime,
                    architecture: architecture
                ) { progress in
                    Task { @MainActor [weak self] in
                        guard
                            let self,
                            self.runtimeTaskIDs[runtime.identifier] == runtimeTaskID
                        else { return }

                        if progress.isIndeterminate {
                            self.setInstallationStep(of: runtime, to: .installing, postNotification: false)
                        } else {
                            self.setInstallationStep(of: runtime, to: .downloading(progress: progress), postNotification: false)
                        }
                    }
                }
                try Task.checkCancellation()
                Logger.appState.debug("Done downloading runtime - \(runtime.name)")

                guard let index = self.downloadableRuntimes.firstIndex(where: { $0.identifier == runtime.identifier }) else { return }
                self.downloadableRuntimes[index].installState = .installed
                self.update()

            } catch is CancellationError {
            } catch {
                Logger.appState.error("Error downloading runtime: \(error.localizedDescription)")
                self.error = error
                if let error = error as? XcodesKitError {
                    self.presentedAlert = .generic(title: localizeString("RuntimeInstallError"), message: error.message)
                } else {
                    self.presentedAlert = .generic(title: localizeString("RuntimeInstallError"), message: error.legibleLocalizedDescription)
                }
            }
        }
    }

    func downloadRuntimeViaArchive(runtime: DownloadableRuntime) {
        runtimeTasks[runtime.identifier]?.cancel()
        let runtimeTaskID = UUID()
        runtimeTaskIDs[runtime.identifier] = runtimeTaskID
        runtimeTasks[runtime.identifier] = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer {
                if self.runtimeTaskIDs[runtime.identifier] == runtimeTaskID {
                    self.runtimeTasks[runtime.identifier] = nil
                    self.runtimeTaskIDs[runtime.identifier] = nil
                }
            }
            do {
                let downloadedURL = try await downloadRuntimeArchive(runtime: runtime, taskID: runtimeTaskID)
                try Task.checkCancellation()
                Logger.appState.debug("Installing runtime: \(runtime.name)")
                try await self.runtimeArchiveInstallService.install(
                    runtime: runtime,
                    archiveURL: downloadedURL,
                    stepChanged: { step in
                        await self.setInstallationStep(of: runtime, to: step)
                    }
                )

                guard let index = self.downloadableRuntimes.firstIndex(where: { $0.identifier == runtime.identifier }) else { return }
                self.downloadableRuntimes[index].installState = .installed
                updateInstalledRuntimes()
            } catch is CancellationError {
            } catch {
                Logger.appState.error("Error downloading runtime: \(error.localizedDescription)")
                self.error = error
                if let error = error as? XcodesKitError {
                    self.presentedAlert = .generic(title: localizeString("RuntimeInstallError"), message: error.message)
                } else {
                    self.presentedAlert = .generic(title: localizeString("RuntimeInstallError"), message: error.legibleLocalizedDescription)
                }
            }
        }
    }

    func downloadRuntimeArchive(runtime: DownloadableRuntime, taskID: UUID? = nil) async throws -> URL {
        let downloader = Downloader(rawValue: Current.defaults.string(forKey: "downloader") ?? "aria2") ?? .aria2

        Logger.appState.info("Downloading \(runtime.visibleIdentifier) with \(downloader)")
        let archiveURL = try await runtimeArchiveService().archiveURL(
            for: runtime,
            destinationDirectory: .xcodesApplicationSupport,
            downloader: downloader
        ) { [weak self] progress in
            let expectedTaskID = taskID
            Task { @MainActor [weak self] in
                if let expectedTaskID, self?.runtimeTaskIDs[runtime.identifier] != expectedTaskID {
                    return
                }
                self?.setInstallationStep(of: runtime, to: .downloading(progress: progress), postNotification: false)
            }
        }
        Logger.appState.info("Using runtime archive at \(archiveURL.path).")
        return archiveURL
    }

    private func runtimeArchiveService() -> RuntimeArchiveService {
        RuntimeArchiveService(
            fileExists: { Current.files.fileExistsAtPath($0.string) },
            download: { runtime, url, destination, downloader, progressChanged in
                let archiveURL = try await self.runtimeArchiveDownloadStrategyService.download(
                    runtime: runtime,
                    url: url,
                    destination: destination,
                    downloader: downloader,
                    progressChanged: progressChanged
                )
                Logger.appState.debug("Done downloading runtime")
                return archiveURL
            }
        )
    }

    private var runtimeArchiveDownloadStrategyService: RuntimeArchiveDownloadStrategyService {
        RuntimeArchiveDownloadStrategyService(
            validateDownloadPath: { path in
                // Validating the ADC path sets the session cookie required for runtime downloads.
                try await self.validateADCSession(path: path)
            },
            aria2Path: { Path(url: Bundle.main.url(forAuxiliaryExecutable: "aria2c")!)! },
            cookiesForURL: { Current.network.session.configuration.httpCookieStorage?.cookies(for: $0) ?? [] }
        )
    }

    private var runtimeArchiveInstallService: RuntimeArchiveInstallService {
        let runtimeService = self.runtimeService
        return RuntimeArchiveInstallService(
            installDiskImage: { url in
                try await runtimeService.installRuntimeImage(dmgURL: url)
            },
            removeArchive: { url in
                try Current.files.removeItem(at: url)
            }
        )
    }

    public func installFromImage(dmgURL: URL) async throws {
        try await self.runtimeService.installRuntimeImage(dmgURL: dmgURL)
    }

    func cancelRuntimeInstall(runtime: DownloadableRuntime) {
        runtimeTasks[runtime.identifier]?.cancel()
        runtimeTasks[runtime.identifier] = nil
        runtimeTaskIDs[runtime.identifier] = nil

        ArchiveCancellationCleanupService(
            removeItem: { try Current.files.removeItem(at: $0) }
        ).cleanupRuntimeArchive(
            for: runtime,
            destinationDirectory: .xcodesApplicationSupport
        )

        guard let index = self.downloadableRuntimes.firstIndex(where: { $0.identifier == runtime.identifier }) else { return }
        self.downloadableRuntimes[index].installState = .notInstalled

        updateInstalledRuntimes()
    }

    func runtimeInstallPath(xcode: Xcode, runtime: DownloadableRuntime) -> Path? {
        guard let relativePath = coreSimulatorInfo(runtime: runtime)?.path["relative"] else {
            return nil
        }

        return Path(url: URL(fileURLWithPath: relativePath.replacingOccurrences(of: "file://", with: "")))
    }

    func installedPlatformRuntime(runtime: DownloadableRuntime) -> InstalledPlatformRuntime? {
        guard let installedRuntime = coreSimulatorInfo(runtime: runtime) else { return nil }
        return InstalledPlatformRuntime(runtime: runtime, installedRuntimeUUID: installedRuntime.uuid)
    }

    func coreSimulatorInfo(runtime: DownloadableRuntime) -> CoreSimulatorImage? {
        let runtimeIdentity = RuntimeIdentity(runtime)
        return installedRuntimes.first { installedRuntime in
            let installedIdentity = RuntimeIdentity(installedRuntime)
            return installedIdentity.build == runtimeIdentity.build &&
                (runtimeIdentity.architectures.isEmpty ||
                 installedIdentity.architectures == runtimeIdentity.architectures)
        }
    }

    func installedPlatformRuntimes() -> [InstalledPlatformRuntime] {
        var seenExactRuntimes = Set<RuntimeIdentity>()
        var seenGenericBuilds = Set<String>()
        return installedRuntimes.compactMap { installedRuntime in
            let identity = RuntimeIdentity(installedRuntime)
            if let runtime = downloadableRuntimes.first(where: {
                RuntimeIdentity($0) == identity
            }), identity.architectures.isEmpty == false {
                guard seenExactRuntimes.insert(identity).inserted else { return nil }
                return InstalledPlatformRuntime(
                    runtime: runtime,
                    installedRuntimeUUID: installedRuntime.uuid
                )
            }

            guard let runtime = downloadableRuntimes.first(where: {
                $0.simulatorVersion.buildUpdate == identity.build &&
                    ($0.architectures == nil || $0.architectures?.isEmpty == true)
            }), seenGenericBuilds.insert(identity.build).inserted
            else {
                return nil
            }

            return InstalledPlatformRuntime(
                runtime: runtime,
                installedRuntimeUUID: installedRuntime.uuid
            )
        }
    }

    func deleteRuntime(runtime: InstalledPlatformRuntime) async throws {
        try await runtimeService.deleteRuntime(identifier: runtime.installedRuntimeUUID)
        try await refreshInstalledRuntimes()
    }

    func confirmDeleteRuntime(runtime: InstalledPlatformRuntime, presentErrorInSettings: Bool = true) {
        deleteRuntimeTask?.cancel()
        let taskID = UUID()
        deleteRuntimeTaskID = taskID
        deleteRuntimeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.deleteRuntimeTaskID == taskID {
                    self.deleteRuntimeTask = nil
                    self.deleteRuntimeTaskID = nil
                }
            }

            do {
                try await self.deleteRuntime(runtime: runtime)
            } catch is CancellationError {
            } catch {
                let deletionError = error
                do {
                    try await self.refreshInstalledRuntimes()
                } catch is CancellationError {
                    return
                } catch {
                    Logger.appState.error("Error refreshing installed runtimes: \(error.localizedDescription)")
                }
                guard self.deleteRuntimeTaskID == taskID else { return }
                self.presentRuntimeDeletionError(deletionError, runtime: runtime, inSettings: presentErrorInSettings)
            }
        }
    }

    /// Shows why a platform couldn't be removed. When it failed because no Xcode is active,
    /// offers to make the newest installed release active and try again.
    func presentRuntimeDeletionError(_ error: Error, runtime: InstalledPlatformRuntime, inSettings: Bool) {
        let message = runtimeDeletionErrorMessage(error)
        if Self.isMissingDeveloperToolError(message) {
            if inSettings {
                presentedPlatformAlert = .noActiveXcode(runtime: runtime, xcode: latestInstalledReleaseXcode)
            } else {
                presentedAlert = .noActiveXcode(runtime: runtime, xcode: latestInstalledReleaseXcode)
            }
        } else if inSettings {
            presentedPlatformAlert = .generic(title: "Error", message: message)
        } else {
            presentedAlert = .generic(title: "Error", message: message)
        }
    }

    /// `xcrun` reports this when the active developer directory is the Command Line Tools,
    /// which don't include `simctl`.
    static func isMissingDeveloperToolError(_ message: String) -> Bool {
        message.contains("unable to find utility") || message.contains("requires Xcode")
    }

    /// The newest installed Xcode that isn't a beta or release candidate.
    var latestInstalledReleaseXcode: Xcode? {
        allXcodes
            .filter { $0.installState.installed && $0.version.prereleaseIdentifiers.isEmpty }
            .max { $0.version < $1.version }
    }

    /// Makes the Xcode active, then tries removing the platform again.
    func selectXcodeAndDeleteRuntime(xcode: Xcode, runtime: InstalledPlatformRuntime, presentErrorInSettings: Bool) {
        select(xcode: xcode)
        // If helper consent is required, the user can retry removal once Xcode is active.
        guard let selectTask, helperInstallState == .installed else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await selectTask.value
            guard !selectTask.isCancelled,
                  self.allXcodes.contains(where: { $0.id == xcode.id && $0.selected }) else { return }
            self.confirmDeleteRuntime(runtime: runtime, presentErrorInSettings: presentErrorInSettings)
        }
    }

    private func runtimeDeletionErrorMessage(_ error: Error) -> String {
        if let error = error as? XcodesKitError {
            return error.message
        }

        return error.localizedDescription
    }
}

private struct RuntimeIdentity: Hashable {
    let build: String
    let architectures: [String]

    init(_ runtime: DownloadableRuntime) {
        build = runtime.simulatorVersion.buildUpdate
        architectures = (runtime.architectures ?? []).map(\.rawValue).sorted()
    }

    init(_ runtime: CoreSimulatorImage) {
        build = runtime.runtimeInfo.build
        architectures = (runtime.runtimeInfo.supportedArchitectures ?? []).map(\.rawValue).sorted()
    }
}

private extension CoreSimulatorImage {
    init(_ runtime: InstalledRuntime) {
        self.init(
            uuid: runtime.identifier.uuidString,
            path: ["relative": runtime.path],
            runtimeInfo: CoreSimulatorRuntimeInfo(
                build: runtime.build,
                supportedArchitectures: runtime.supportedArchitectures
            )
        )
    }
}

// MARK: - Automatic platform downloads

/// The simulator platforms to download automatically after Xcodes installs an Xcode, as chosen in Settings.
struct AutoDownloadPlatformsSelection: Equatable {
    static let defaultsKey = "autoDownloadPlatforms"
    static let choosablePlatforms: [DownloadableRuntime.Platform] = [.iOS, .watchOS, .visionOS, .tvOS]
    private static let allToken = "all"

    var isAll: Bool
    var platforms: Set<DownloadableRuntime.Platform>

    init(isAll: Bool = false, platforms: Set<DownloadableRuntime.Platform> = []) {
        self.isAll = isAll
        self.platforms = platforms
    }

    /// Parses the stored value: "all", or a comma-separated list of platform identifiers.
    init(rawValue: String) {
        let components = rawValue.split(separator: ",").map(String.init)
        self.isAll = components.contains(Self.allToken)
        self.platforms = Set(components.compactMap(DownloadableRuntime.Platform.init(rawValue:)))
    }

    var rawValue: String {
        if isAll { return Self.allToken }
        return Self.choosablePlatforms.filter(platforms.contains).map(\.rawValue).joined(separator: ",")
    }

    var isEmpty: Bool {
        !isAll && platforms.isEmpty
    }

    func includes(_ platform: DownloadableRuntime.Platform) -> Bool {
        isAll || platforms.contains(platform)
    }
}

extension AppState {
    /// Picks one runtime per selected platform that matches the Xcode's SDKs and the architecture variant,
    /// skipping platforms that are already installed or installing.
    static func runtimesToAutoDownload(
        sdkBuilds: [String],
        downloadableRuntimes: [DownloadableRuntime],
        selection: AutoDownloadPlatformsSelection,
        variant: ArchitectureVariant,
        isInstalled: (DownloadableRuntime) -> Bool
    ) -> [DownloadableRuntime] {
        guard !selection.isEmpty else { return [] }

        let candidates = downloadableRuntimes.filter { runtime in
            selection.includes(runtime.platform) &&
                sdkBuilds.contains { runtime.sdkBuildUpdate?.contains($0) ?? false } &&
                runtime.supports(variant)
        }

        var runtimesByPlatform: [DownloadableRuntime.Platform: DownloadableRuntime] = [:]
        for runtime in candidates {
            guard let existing = runtimesByPlatform[runtime.platform] else {
                runtimesByPlatform[runtime.platform] = runtime
                continue
            }
            // Prefer the newest simulator build for the platform
            if runtime.simulatorVersion.buildUpdate.localizedStandardCompare(existing.simulatorVersion.buildUpdate) == .orderedDescending {
                runtimesByPlatform[runtime.platform] = runtime
            }
        }

        return runtimesByPlatform.values
            .filter { runtime in
                if case .installing = runtime.installState { return false }
                return !isInstalled(runtime)
            }
            .sorted { Self.platformOrder($0.platform) < Self.platformOrder($1.platform) }
    }

    private static func platformOrder(_ platform: DownloadableRuntime.Platform) -> Int {
        AutoDownloadPlatformsSelection.choosablePlatforms.firstIndex(of: platform) ?? .max
    }

    /// Downloads the platforms chosen in Settings for an Xcode being installed, in parallel with each
    /// other and with the Xcode download, the same as pressing several Install buttons in the info pane.
    func autoDownloadPlatforms(for availableXcode: AvailableXcode) {
        let selection = AutoDownloadPlatformsSelection(rawValue: Current.defaults.string(forKey: AutoDownloadPlatformsSelection.defaultsKey) ?? "")
        guard !selection.isEmpty, let sdkBuilds = availableXcode.sdks?.allBuilds, !sdkBuilds.isEmpty else { return }

        let variant = Current.defaults.string(forKey: "selectedRuntimeArchitecture").flatMap(ArchitectureVariant.init(rawValue:)) ?? .defaultForMachine()
        let runtimes = Self.runtimesToAutoDownload(
            sdkBuilds: sdkBuilds,
            downloadableRuntimes: downloadableRuntimes,
            selection: selection,
            variant: variant,
            isInstalled: { self.coreSimulatorInfo(runtime: $0) != nil }
        )
        guard !runtimes.isEmpty else { return }
        Logger.appState.info("Automatically downloading platforms: \(runtimes.map(\.name).joined(separator: ", "))")

        runtimes.forEach(downloadRuntime(runtime:))
    }
}

private extension DownloadableRuntime {
    func supports(_ variant: ArchitectureVariant) -> Bool {
        guard let architectures, !architectures.isEmpty else { return true }
        switch variant {
        case .universal:
            return architectures.isUniversal
        case .appleSilicon:
            return architectures.isAppleSilicon
        }
    }
}

// MARK: - Platforms of an Xcode

extension DownloadableRuntime.Platform {
    /// The order platforms are listed in: iOS, watchOS, visionOS, tvOS.
    var displayOrder: Int {
        switch self {
        case .iOS: return 0
        case .watchOS: return 1
        case .visionOS: return 2
        case .tvOS: return 3
        case .macOS: return 4
        }
    }
}

extension AppState {
    /// Installed simulator runtimes that match this Xcode's SDKs and no other installed Xcode's,
    /// so they can be offered for removal along with it.
    func installedRuntimesUsedOnly(by xcode: Xcode) -> [InstalledPlatformRuntime] {
        func runtimes(matching xcode: Xcode) -> Set<String> {
            let builds = xcode.platformSDKBuilds
            return Set(downloadableRuntimes
                .filter { runtime in builds.contains { runtime.sdkBuildUpdate?.contains($0) ?? false } }
                .map(\.identifier))
        }

        let otherInstalledXcodes = allXcodes.filter { $0.id != xcode.id && $0.installState.installed }
        guard otherInstalledXcodes.allSatisfy({ !$0.platformSDKBuilds.isEmpty }) else { return [] }
        let usedElsewhere = otherInstalledXcodes.reduce(into: Set<String>()) { $0.formUnion(runtimes(matching: $1)) }
        let candidates = runtimes(matching: xcode).subtracting(usedElsewhere)

        return installedPlatformRuntimes()
            .filter { candidates.contains($0.runtime.identifier) }
            .sorted { ($0.runtime.platform.displayOrder, $0.runtime.name) < ($1.runtime.platform.displayOrder, $1.runtime.name) }
    }

    /// Uninstalls an Xcode, then removes the given simulator runtimes.
    @discardableResult
    func uninstall(xcode: Xcode, removingRuntimes runtimes: [InstalledPlatformRuntime]) -> Task<Void, Never>? {
        guard let installedPath = xcode.installedPath else { return nil }
        uninstall(xcode: xcode)
        guard !runtimes.isEmpty, let removalTask = uninstallTask else { return uninstallTask }
        return Task { @MainActor [weak self] in
            await removalTask.value
            // Failed or cancelled removal leaves the Xcode in the list. Keep its platforms too.
            guard let self, !Task.isCancelled, !removalTask.isCancelled,
                  !self.allXcodes.contains(where: { $0.installedPath == installedPath }) else { return }
            let removableRuntimeIDs = Set(self.installedRuntimesUsedOnly(by: xcode).map(\.id))
            for runtime in runtimes where removableRuntimeIDs.contains(runtime.id) {
                do {
                    try await self.deleteRuntime(runtime: runtime)
                } catch {
                    self.presentRuntimeDeletionError(error, runtime: runtime, inSettings: false)
                    return
                }
            }
        }
    }
}
