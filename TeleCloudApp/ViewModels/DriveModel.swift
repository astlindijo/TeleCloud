import AppKit
import CryptoKit
import FileProvider
import Network
import Observation
import ServiceManagement
import Security
import TeleCloudCore
import TelegramKit

@MainActor
@Observable
final class DriveModel {
    enum Section: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case activity = "Activity"
        case transfers = "Transfers"
        case storage = "Storage"
        case settings = "Settings"
        case account = "Telegram Account"
        case recovery = "Backup and Recovery"

        var id: Self { self }

        var icon: String {
            switch self {
            case .overview: "cloud"
            case .activity: "clock.arrow.circlepath"
            case .transfers: "arrow.up.arrow.down"
            case .storage: "internaldrive"
            case .settings: "gearshape"
            case .account: "paperplane"
            case .recovery: "externaldrive.badge.timemachine"
            }
        }
    }

    static let folderMode = Bundle.main.object(forInfoDictionaryKey: "TeleCloudFolderMode") as? Bool == true

    var uploadFolder: URL?
    private(set) var uploadChannel: TelegramChannel?
    private(set) var folderStatus: String?
    private(set) var watchingFolder = false
    private(set) var folderSessionError: String?
    @ObservationIgnored private var folderTask: Task<Void, Never>?

    var section: Section? = .account
    private(set) var settings = DriveSettings()
    private(set) var stats: DriveStats?
    private(set) var activity: [DriveChange] = []
    private(set) var localBytes: Int64?
    private(set) var registered = false
    private(set) var hasCredentials = false
    private(set) var loginStatus = SMAppService.mainApp.status
    private(set) var state = TelegramAuthorizationState.initializing
    private(set) var sessionActive = false
    private(set) var channels: [TelegramChannel]?
    private(set) var operation: String?
    enum StartupIssue {
        case provisioning, storage(String)
    }
    private(set) var startupIssue: StartupIssue?
    var error: String?
    var notice: String?
    private(set) var retryError: String?
    private(set) var networkAvailable: Bool?
    private(set) var uploadProgress: TransferState?
    private(set) var downloadProgress: TransferState?
    private(set) var queuedDownloads: [DriveItem] = []
    private(set) var uploadSuspended = false
    private(set) var downloadRetryError: String?

    struct TransferState: Sendable {
        let total: Int64
        let completed: Int64
        let files: Int?
    }

    @ObservationIgnored private var environment: CoreEnvironment?
    @ObservationIgnored private var restoredFolderSession = false
    @ObservationIgnored private var session: TelegramSession?
    @ObservationIgnored private var authorizationWatch: Task<Void, Never>?
    @ObservationIgnored private var localMeasurement: Task<Void, Never>?
    @ObservationIgnored private var materializationWatch: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var networkMonitor: NWPathMonitor?
    @ObservationIgnored private var progressMonitors: [(Progress, NSKeyValueObservation)] = []
    @ObservationIgnored private var nextRetry = ContinuousClock.now
    @ObservationIgnored private var nextMaintenance = ContinuousClock.now
    @ObservationIgnored private var retryDownloadsOnConnect = true
    @ObservationIgnored private var downloadRequests: Set<UUID> = []
    @ObservationIgnored private var retryDelay: Int64 = 30
    @ObservationIgnored private var lastCacheChange: Int64?

    var available: Bool { startupIssue == nil && environment != nil }
    var configured: Bool { settings.channel != nil && hasCredentials }
    var channelLabel: String? { settings.channelTitle.flatMap { $0.isEmpty ? nil : $0 } }
    var connectionLabel: String {
        if Self.folderMode { return "Folder uploads" }
        if !available { return "Storage unavailable" }
        if configured && networkAvailable == false { return "Network unavailable" }
        return configured ? "Account configured" : "Set up Telegram"
    }

    var syncLabel: String {
        if !available { return "Unavailable" }
        if settings.paused { return "Paused" }
        if !registered { return "Finder not registered" }
        if uploadSuspended { return "Upload stopped" }
        if let stats, stats.pendingUploads > 0 { return "Uploads pending" }
        if !settings.automaticSync { return "Manual sync" }
        return configured ? "Ready" : "Account required"
    }

    init() {
        if !Self.folderMode {
            openStorage()
            if configured { section = .overview }
        }
    }

    func openStorage() {
        guard environment == nil else { return }
        do {
            let environment = try CoreEnvironment.live()
            self.environment = environment
            startupIssue = nil
            loadLocalState(environment)
            startAutomaticRetry()
            watchMaterializedFiles()
        } catch DriveError.unconfigured {
            startupIssue = .provisioning
        } catch {
            startupIssue = .storage(error.localizedDescription)
        }
    }

    func load() async {
        guard let environment else { return }
        do {
            let domain = try await FinderDomain.registration()
            let newlyRegistered = !registered && domain != nil
            registered = domain != nil
            observeTransfers(in: domain)
            loadLocalState(environment)
            if newlyRegistered { environment.eviction.schedule() }
            refreshLocalUsage()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func refreshSnapshot() {
        guard let environment else { return }
        loadLocalState(environment)
    }

    private func loadLocalState(_ environment: CoreEnvironment) {
        settings = environment.settings.load()
        hasCredentials = environment.hasCredentials()
        loginStatus = SMAppService.mainApp.status
        do {
            stats = try environment.store.stats()
            queuedDownloads = try environment.store.queuedDownloads()
            uploadSuspended = try environment.store.isUploadSuspended()
            if queuedDownloads.isEmpty { downloadRetryError = nil }
            activity = try environment.store.recent(limit: 50)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func beginLogin(apiID: String, apiHash: String) async {
        await performLogin("Starting Telegram…") {
            let trimmedID = apiID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let apiID = Int32(trimmedID), apiID > 0 else { throw AppError.invalidAPIID }
            let apiHash = apiHash.trimmingCharacters(in: .whitespacesAndNewlines)
            guard apiHash.utf8.count == 32, apiHash.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }) else { throw AppError.invalidAPIHash }
            await closeSession()
            if Self.folderMode {
                let old = try FolderSessionKeychain.read()
                let key = old?.databaseKey ?? SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                let saved = FolderSessionKeychain.Credentials(apiID: apiID, apiHash: apiHash, databaseKey: key)
                try FolderSessionKeychain.save(saved, replacing: old != nil)
                hasCredentials = true
                try await openFolderSession(saved)
            } else if let environment {
                watch(try await environment.beginLogin(apiID: apiID, apiHash: apiHash))
            }
        }
    }

    func checkFolderConnection() async {
        await performLogin("Testing Telegram connection…") {
            guard Self.folderMode, let session else { throw AppError.missingSession }
            try await session.waitUntilConnected()
            notice = "Telegram sign-in and connection verified."
        }
    }

    func chooseUploadFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Watch This Folder"
        panel.message = "Choose a folder dedicated to Telegram uploads."
        if panel.runModal() == .OK { uploadFolder = panel.url }
    }

    func startFolderUploads() {
        guard Self.folderMode, state == .ready, !watchingFolder,
              let session, let folder = uploadFolder, let channel = uploadChannel else { return }
        let stateDirectory = URL.applicationSupportDirectory.appendingPathComponent("TeleCloud Folder Uploads", isDirectory: true)
        let uploader = FolderUploads(folder: folder, state: stateDirectory, channel: channel.id)
        watchingFolder = true
        folderSessionError = nil
        folderTask = Task { [weak self] in
            defer {
                self?.watchingFolder = false
                self?.folderTask = nil
            }
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            var count = 0
            var delay = 5
            while !Task.isCancelled {
                do {
                    self?.folderStatus = "Checking folder and sending ready files…"
                    let report = try await uploader.scan(session: session)
                    count += report.uploaded.count
                    let summary = "\(count) uploaded this run · \(report.waiting) waiting · \(report.skipped) skipped"
                    self?.folderStatus = summary
                    self?.folderSessionError = nil
                    delay = 5
                } catch is CancellationError {
                    break
                } catch {
                    self?.folderStatus = "Waiting to retry…"
                    self?.folderSessionError = error.localizedDescription
                    delay = min(delay * 2, 300)
                    if case TelegramError.rateLimited(let seconds) = error { delay = max(delay, seconds) }
                }
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { break }
            }
            self?.folderStatus = "Folder uploads stopped."
        }
    }

    func stopFolderUploads() {
        folderTask?.cancel()
    }

    private func performLogin(_ title: String, action: () async throws -> Void) async {
        if Self.folderMode {
            guard operation == nil else { return }
            operation = title
            error = nil
            notice = nil
            defer { operation = nil }
            do { try await action() }
            catch { self.error = error.localizedDescription }
        } else {
            await perform(title) { _ in try await action() }
        }
    }

    func restoreFolderSession() async {
        guard Self.folderMode, !restoredFolderSession else { return }
        restoredFolderSession = true
        await resumeLogin()
    }

    func resumeLogin() async {
        if Self.folderMode {
            await performLogin("Opening Telegram session…") {
                guard let saved = try FolderSessionKeychain.read() else {
                    hasCredentials = false
                    return
                }
                hasCredentials = true
                await closeSession()
                try await openFolderSession(saved)
            }
        } else {
            await perform("Opening Telegram session…") { environment in
                watch(try await environment.openSession())
            }
        }
    }

    private func openFolderSession(_ saved: FolderSessionKeychain.Credentials) async throws {
        guard let library = Bundle.main.privateFrameworksURL?.appendingPathComponent("libtdjson.dylib") else {
            throw AppError.missingSession
        }
        let directory = URL.applicationSupportDirectory.appendingPathComponent("TeleCloud/Telegram", isDirectory: true)
        let credentials = TelegramCredentials(apiID: saved.apiID, apiHash: saved.apiHash, databaseKey: saved.databaseKey)
        watch(try await TelegramSession(libraryURL: library, directory: directory, credentials: credentials))
    }

    func submitAuthorization(_ value: String) async {
        await performLogin("Waiting for Telegram…") {
            guard let session else { throw AppError.missingSession }
            switch state {
            case .phoneNumber:
                try await session.submitPhone(value.trimmingCharacters(in: .whitespacesAndNewlines))
            case .code:
                try await session.submitCode(value.trimmingCharacters(in: .whitespacesAndNewlines))
            case .password:
                try await session.submitPassword(value)
            default:
                return
            }
            state = await session.authorizationState()
        }
    }

    func closeLogin() async {
        await performLogin("Closing Telegram session…") {
            folderTask?.cancel()
            await folderTask?.value
            if Self.folderMode, let session, await session.authorizationState() == .ready {
                try await session.logout()
                try FolderSessionKeychain.remove()
                hasCredentials = false
            }
            await closeSession()
        }
    }

    func loadChannels() async {
        await performLogin("Looking for Telegram channels…") {
            guard let session else { throw AppError.missingSession }
            channels = try await session.privateChannels()
        }
    }

    func configure(channelID: String?, title: String) async {
        await performLogin("Verifying private channel…") {
            guard let session else { throw AppError.missingSession }
            let previous = Self.folderMode ? nil : settings.channel
            let channel: TelegramChannel
            if let channelID {
                guard let id = Int64(channelID.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw AppError.invalidChannel
                }
                if let previous, previous != id { throw AppError.channelBound }
                channel = try await session.privateChannel(id: id)
            } else {
                guard previous == nil else { throw AppError.channelBound }
                let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { throw AppError.invalidChannel }
                channel = try await session.createPrivateChannel(title: title)
            }
            if Self.folderMode {
                uploadChannel = channel
                notice = "Telegram destination selected."
                return
            }
            guard let environment else { throw AppError.appGroupUnavailable }
            var updated = settings
            updated.channel = channel.id
            updated.channelTitle = channel.title
            updated.paused = false
            try environment.settings.save(updated)
            await closeSession()
            section = .overview
            operation = "Loading the storage channel…"
            try await registerFinder(environment)
            notice = "TeleCloud is ready in Finder under Locations."
            try await FinderDomain.reveal()
        }
    }

    func testConnection() async {
        await perform("Testing Telegram connection…") { environment in
            guard let channelID = settings.channel else { throw AppError.invalidChannel }
            let session = try await environment.openSession()
            do {
                try await session.waitUntilConnected()
                let channel = try await session.privateChannel(id: channelID)
                await session.close()
                notice = "Connected to \(channel.title)."
            } catch {
                await session.close()
                throw error
            }
        }
    }

    func register() async {
        await perform("Registering with Finder…") { environment in
            guard configured, !sessionActive else { throw AppError.incompleteSetup }
            try await registerFinder(environment)
        }
    }

    private func registerFinder(_ environment: CoreEnvironment) async throws {
        if try !environment.store.isUploadSuspended() {
            try await environment.sync.retry(resumeSuspended: false)
        }
        try await FinderDomain.register()
        registered = true
        retryDownloadsOnConnect = true
        environment.eviction.schedule()
        observeTransfers(in: try await FinderDomain.registration())
        try await FinderDomain.signalAuthenticationResolved()
        refreshLocalUsage()
    }

    func openFinder() async {
        await perform("Opening Finder…") { _ in
            try await FinderDomain.reveal()
        }
    }

    func syncNow(resumeUpload: Bool = false) async {
        await perform("Syncing files…") { environment in
            guard !settings.paused else { throw AppError.syncPaused }
            try await syncing(environment, refresh: true) {
                if !resumeUpload, try environment.store.isUploadSuspended() { throw AppError.uploadSuspended }
                try await environment.sync.retry(resumeSuspended: resumeUpload)
                if !resumeUpload {
                    _ = try await environment.sync.performMaintenance(automatic: false)
                }
            }
            retryError = nil
            retryDelay = 30
            nextRetry = .now
            notice = "Synchronization complete."
        }
    }

    // Pulling changes can succeed before a later snapshot fails. Finder still
    // needs the new revision, and the original error must reach the user.
    private func syncing(_ environment: CoreEnvironment, refresh: Bool = false,
                         action: () async throws -> Void) async throws {
        let before = try environment.store.revision()
        let epoch = try environment.store.anchorEpoch()
        var failure: Error?
        do {
            try await action()
        } catch {
            failure = error
        }
        let changed = (try? environment.store.revision()) != before || (try? environment.store.anchorEpoch()) != epoch
        if registered && (changed || (refresh && failure == nil)) {
            environment.eviction.schedule()
            do {
                try await FinderDomain.signalChanges()
            } catch {
                if failure == nil { throw error }
            }
        }
        if let failure { throw failure }
    }

    // Cancellation must stay available while the app or the provider owns the sync lock.
    func cancelUpload() {
        guard let environment else { return }
        do {
            try environment.store.cancelUpload()
            retryError = nil
            loadLocalState(environment)
            notice = uploadSuspended ? "Upload stopped. Your changes stay on this Mac until you retry." : "No upload pending."
        } catch {
            self.error = error.localizedDescription
        }
    }

    func cancelDownload(_ id: UUID) {
        guard let environment else { return }
        do {
            try environment.store.cancelDownload(id)
            downloadRequests.remove(id)
            notice = "Download canceled. The file stays in Telegram."
            loadLocalState(environment)
        } catch {
            self.error = error.localizedDescription
        }
    }

    // While File Provider acknowledges one request, the user may cancel a later one.
    private func requestDownloads(_ ids: [UUID]) async throws {
        downloadRequests = Set(ids)
        defer { downloadRequests.removeAll() }
        try await FinderDomain.requestDownloads(ids) { downloadRequests.contains($0) }
    }

    func retryDownload(_ id: UUID) async {
        await perform("Requesting download…") { environment in
            guard !settings.paused else { throw AppError.syncPaused }
            guard try environment.store.queuedDownloads().contains(where: { $0.id == id }) else { return }
            try await requestDownloads([id])
            downloadRetryError = nil
            if notice == nil { notice = "Finder accepted the download request." }
        }
    }

    private func startAutomaticRetry() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previous = self.networkAvailable
                self.networkAvailable = reachable
                if reachable && previous != true {
                    self.nextRetry = .now
                    self.nextMaintenance = .now
                    self.retryDownloadsOnConnect = true
                    if self.configured && !self.registered { await self.load() }
                    await self.retryInBackground()
                }
            }
        }
        networkMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "com.telecloud.network-monitor"))
        retryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                if Task.isCancelled { return }
                self?.checkForCacheChanges()
                await self?.retryInBackground()
            }
        }
    }

    // A short-lived extension may exit before its delayed eviction runs.
    // Check for cross-process writes during the menu app's existing retry wake.
    private func checkForCacheChanges() {
        guard registered, let environment, let version = try? environment.store.dataVersion(),
              version != lastCacheChange else { return }
        lastCacheChange = version
        if (try? environment.store.hasEvictionWork()) == true {
            environment.eviction.schedule()
        }
    }

    private func retryInBackground() async {
        guard operation == nil, !sessionActive, networkAvailable == true,
              let environment, ContinuousClock.now >= nextRetry else { return }
        let config = environment.settings.load()
        guard config.automaticSync, !config.paused, config.channel != nil, environment.hasCredentials() else { return }
        let retryUploads = (try? environment.store.hasPendingChanges()) == true
            && (try? environment.store.isUploadSuspended()) == false
        let maintenanceDue = ContinuousClock.now >= nextMaintenance
        let retryDownloads = retryDownloadsOnConnect && registered
        guard retryUploads || maintenanceDue || retryDownloads else { return }
        operation = retryUploads ? "Retrying pending uploads…" : "Checking for changes…"
        defer {
            operation = nil
            loadLocalState(environment)
        }
        if retryDownloads {
            retryDownloadsOnConnect = false
            do {
                try await requestDownloads(environment.store.queuedDownloads().map(\.id))
                downloadRetryError = nil
            } catch {
                downloadRetryError = error.localizedDescription
            }
        }
        do {
            try await syncing(environment) {
                if retryUploads { try await environment.sync.retry(automatic: true) }
                if maintenanceDue {
                    _ = try await environment.sync.performMaintenance()
                    nextMaintenance = .now + .seconds(300)
                }
            }
            retryError = nil
            retryDelay = 30
            nextRetry = .now
        } catch is CancellationError {
            retryError = nil
        } catch {
            retryError = error.localizedDescription
            let wait: Int64
            if case TelegramError.rateLimited(let seconds) = error {
                wait = max(retryDelay, Int64(seconds))
            } else {
                wait = retryDelay
            }
            nextRetry = .now + .seconds(wait)
            retryDelay = min(retryDelay * 2, 300)
        }
    }

    func recover() async {
        await perform("Rebuilding from Telegram…") { environment in
            try await syncing(environment, refresh: true) { try await environment.sync.recover() }
            notice = "Metadata recovered from Telegram."
        }
    }

    func backUpMetadata() async {
        await perform("Backing up metadata…") { environment in
            try await syncing(environment) { try await environment.sync.backup() }
            notice = "Metadata snapshot saved in Telegram."
        }
    }

    func orphanedBlocks() async -> [Int64] {
        var ids: [Int64] = []
        await perform("Checking Telegram for unused blocks…") { environment in
            ids = try await environment.sync.orphanedBlocks()
            if ids.isEmpty { notice = "No unused blocks found." }
        }
        return ids
    }

    func purgeOrphans(_ ids: [Int64]) async {
        guard !ids.isEmpty else { return }
        await perform("Deleting unused blocks from Telegram…") { environment in
            try await environment.sync.purgeOrphans(ids)
            notice = "Remote storage cleanup finished."
        }
    }

    func setPreference<Value>(_ keyPath: WritableKeyPath<DriveSettings, Value>, to value: Value) {
        guard operation == nil, let environment else { return }
        var updated = settings
        updated[keyPath: keyPath] = value
        do {
            try environment.settings.save(updated)
            if !settings.automaticSync && updated.automaticSync {
                nextMaintenance = .now
                retryDownloadsOnConnect = true
            }
            settings = updated
        } catch {
            self.error = error.localizedDescription
        }
    }

    func setPaused(_ paused: Bool) async {
        await perform(paused ? "Pausing sync…" : "Resuming sync…") { environment in
            var updated = settings
            updated.paused = paused
            try environment.settings.save(updated)
            if registered { environment.eviction.schedule() }
            if !paused {
                if registered {
                    let domain = try await FinderDomain.registration()
                    let manager = domain.flatMap { NSFileProviderManager(for: $0) }
                    try await manager?.signalErrorResolved(NSFileProviderError(.serverUnreachable))
                }
                try await syncing(environment, refresh: true) {
                    try await environment.sync.retry(automatic: true)
                }
            }
        }
    }

    func setCacheBudget(_ bytes: Int64) async {
        await perform("Updating storage settings…") { environment in
            guard bytes > 0 else { throw AppError.invalidCacheBudget }
            var updated = settings
            updated.cacheBudget = bytes
            try environment.settings.save(updated)
        }
    }

    func setEvictionPolicy(_ policy: EvictionPolicy) async {
        await perform("Updating online-only storage…") { environment in
            var updated = settings
            updated.evictionPolicy = policy
            try environment.settings.save(updated)
            if registered { environment.eviction.schedule() }
        }
    }

    func setDownloadBudget(_ bytes: Int64) async {
        await perform("Updating download cache…") { environment in
            guard bytes > 0 else { throw AppError.invalidCacheBudget }
            var updated = settings
            updated.downloadBudget = bytes
            try environment.settings.save(updated)
            if registered { environment.eviction.schedule() }
        }
    }

    func setEncryption(_ enabled: Bool) async {
        await perform("Updating encryption…") { environment in
            var updated = settings
            updated.encryption = enabled
            try environment.settings.save(updated)
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) async {
        await perform("Updating login item…") { _ in
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        }
    }

    func evictDownloads() async {
        await perform("Removing local downloads…") { environment in
            defer { refreshLocalUsage() }
            let report = try await environment.eviction.removeDownloads()
            if report.retained > 0 {
                notice = "Removed \(report.removed) local downloads. Kept \(report.retained) that aren’t eligible."
            } else if report.removed == 0 {
                notice = "No eligible downloads to remove."
            } else {
                notice = "Removed local downloads. Your files are still available in Finder."
            }
        }
    }

    private func watchMaterializedFiles() {
        materializationWatch = Task { [weak self] in
            let events = NotificationCenter.default.notifications(named: .fileProviderMaterializedSetDidChange)
            // A login launch can start the menu bar app without opening the main window.
            if self?.configured == true { await self?.load() }
            for await _ in events {
                guard let self, !Task.isCancelled else { return }
                guard self.registered else { continue }
                self.environment?.eviction.schedule()
                self.refreshLocalUsage()
            }
        }
    }

    func refreshLocalUsage() {
        localMeasurement?.cancel()
        guard registered, let environment else {
            localBytes = nil
            return
        }
        localMeasurement = Task { [weak self] in
            let bytes = try? await environment.eviction.materializedBytes()
            guard !Task.isCancelled else { return }
            self?.localBytes = bytes
        }
    }

    private func observeTransfers(in domain: NSFileProviderDomain?) {
        guard let domain, let manager = NSFileProviderManager(for: domain) else {
            progressMonitors.removeAll()
            uploadProgress = nil
            downloadProgress = nil
            return
        }
        guard progressMonitors.isEmpty else { return }
        for isUpload in [true, false] {
            let progress = manager.globalProgress(for: isUpload ? .uploading : .downloading)
            let token = progress.observe(\.fractionCompleted, options: [.initial, .new]) { [weak self] progress, _ in
                let current = progress.isFinished ? nil : TransferState(
                    total: progress.totalUnitCount, completed: progress.completedUnitCount,
                    files: progress.fileTotalCount
                )
                Task { @MainActor [weak self] in
                    guard let self, self.registered else { return }
                    let previous = isUpload ? self.uploadProgress : self.downloadProgress
                    if isUpload { self.uploadProgress = current } else { self.downloadProgress = current }
                    if previous != nil, current == nil {
                        self.environment?.eviction.schedule()
                    }
                }
            }
            progressMonitors.append((progress, token))
        }
    }

    func disconnect() async {
        await perform("Disconnecting Telegram…") { environment in
            await closeSession()
            var updated = settings
            updated.paused = true
            try environment.settings.save(updated)
            let preserved = try await FinderDomain.remove()
            registered = false
            observeTransfers(in: nil)
            refreshLocalUsage()
            if let preserved { NSWorkspace.shared.activateFileViewerSelecting([preserved]) }
            let session = try await environment.openSession()
            do {
                try await session.logout()
                await session.close()
            } catch {
                await session.close()
                throw error
            }
            try environment.clearCredentials()
            notice = "Telegram account disconnected."
        }
    }

    func exportKey() async {
        await perform("Exporting recovery key…") { environment in
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "TeleCloud Recovery Key.txt"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            let key = try environment.exportRecoveryKey()
            try Self.writePrivateKey(key, to: url)
            notice = "Recovery key exported."
        }
    }

    func importKey() async {
        await perform("Importing recovery key…") { environment in
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            guard panel.runModal() == .OK, let url = panel.url else { return }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: 1_025) ?? Data()
            guard data.count <= 1024, let key = String(data: data, encoding: .utf8) else {
                throw AppError.invalidRecoveryKey
            }
            try environment.importRecoveryKey(key.trimmingCharacters(in: .whitespacesAndNewlines))
            notice = "Recovery key saved in Keychain."
        }
    }

    private static func writePrivateKey(_ key: String, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: Data((key + "\n").utf8))
            try file.synchronize()
            try file.close()
        } catch {
            try? file.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func watch(_ session: TelegramSession) {
        authorizationWatch?.cancel()
        self.session = session
        sessionActive = true
        state = .initializing
        authorizationWatch = Task { [weak self] in
            for await state in await session.authorizationStates() {
                guard !Task.isCancelled, let self else { return }
                if DriveModel.folderMode, self.state == .ready, state != .ready {
                    self.stopFolderUploads()
                }
                self.state = state
            }
        }
    }

    func prepareToQuit() async {
        stopFolderUploads()
        await folderTask?.value
        await closeSession()
    }

    private func closeSession() async {
        authorizationWatch?.cancel()
        authorizationWatch = nil
        if let session { await session.close() }
        uploadChannel = nil
        folderStatus = nil
        folderSessionError = nil
        session = nil
        state = .initializing
        sessionActive = false
        channels = nil
    }

    deinit {
        folderTask?.cancel()
        authorizationWatch?.cancel()
        localMeasurement?.cancel()
        materializationWatch?.cancel()
        retryTask?.cancel()
        networkMonitor?.cancel()
    }

    private func perform(_ title: String, action: (CoreEnvironment) async throws -> Void) async {
        guard operation == nil else { return }
        guard let environment else {
            error = AppError.appGroupUnavailable.localizedDescription
            return
        }
        operation = title
        error = nil
        notice = nil
        defer {
            operation = nil
            loadLocalState(environment)
        }
        do {
            try await action(environment)
        } catch is CancellationError {
            if notice == nil { notice = "Operation canceled." }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private enum AppError: LocalizedError {
    case invalidAPIID, invalidAPIHash, missingSession, invalidChannel, channelBound, incompleteSetup
    case invalidCacheBudget, invalidRecoveryKey, syncPaused, uploadSuspended, appGroupUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidAPIID: "Enter the numeric API ID from my.telegram.org."
        case .invalidAPIHash: "Enter the 32-character API hash from my.telegram.org."
        case .missingSession: "Start or resume the Telegram session first."
        case .invalidChannel: "Enter a valid channel ID or name."
        case .channelBound: "This local drive is already linked to a different storage channel."
        case .incompleteSetup: "Complete Telegram storage setup before registering with Finder."
        case .invalidCacheBudget: "Enter a cache size greater than zero."
        case .invalidRecoveryKey: "Choose a TeleCloud recovery key text file."
        case .syncPaused: "Resume synchronization before retrying transfers."
        case .uploadSuspended: "Retry the stopped upload in Transfers before syncing."
        case .appGroupUnavailable: "TeleCloud could not access its shared container. Check the app’s signing and App Group configuration."
        }
    }
}


/// The standalone build uses the per-user macOS login Keychain. Provisioned
/// File Provider builds continue to use their shared data-protection Keychain.
private enum FolderSessionKeychain {
    struct Credentials: Codable {
        let apiID: Int32
        let apiHash: String
        let databaseKey: Data
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.telecloud.TeleCloud.folder-session",
         kSecAttrAccount as String: "telegram"]
    }

    static func read() throws -> Credentials? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw DriveError.keychain(status) }
        return try JSONDecoder().decode(Credentials.self, from: data)
    }

    static func save(_ credentials: Credentials, replacing: Bool) throws {
        let data = try JSONEncoder().encode(credentials)
        var attributes = query
        attributes[kSecValueData as String] = data
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard replacing else { throw DriveError.busy }
            let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard updated == errSecSuccess else { throw DriveError.keychain(updated) }
        } else if status != errSecSuccess {
            throw DriveError.keychain(status)
        }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw DriveError.keychain(status) }
    }
}
