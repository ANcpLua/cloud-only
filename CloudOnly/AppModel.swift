import AppKit
import Foundation

enum SweepState: Equatable {
    case idle
    case sweeping
    case finished
    case unavailable(message: String)
    case blocked(message: String)
}

/// What the menu knows about bird's download queue.
enum QueueReading: Equatable {
    /// Not asked yet this session.
    case unread
    /// fileproviderd did not answer.
    case unreadable
    case known(DownloadQueue)

    var pendingBytes: Int64? {
        if case .known(let queue) = self { return queue.pendingBytes }
        return nil
    }
}

/// Semantic state driving both the colored menu bar icon and popover header badge.
enum MenuBarTone: Equatable, Sendable {
    case clear
    case uploading
    case attention
    case error
    case neutral
}

struct MenuBarBadge: Equatable, Sendable {
    var symbol: String
    var tone: MenuBarTone
}

/// Presentation state for the menu. Every number it exposes comes from a
/// `DriveStats`, `SweepOutcome` or `DownloadQueue` the engine measured;
/// nothing is derived from a request having merely returned.
@MainActor
final class AppModel: ObservableObject {
    /// The setting that turns the watchdog on. The key predates the watchdog
    /// and was already set on the Macs this ships to.
    nonisolated static let watchdogKey = "autoClearEnabled"
    /// Automatically dedupes local videos at the decoded frame layer before upload.
    nonisolated static let autoDedupeKey = "autoDedupeEnabled"

    @Published private(set) var state: SweepState = .idle
    @Published private(set) var stats: DriveStats?
    @Published private(set) var storage: StorageGauge?
    @Published private(set) var lastOutcome: SweepOutcome?
    @Published private(set) var queue: QueueReading = .unread
    @Published private(set) var uploadProgress: DownloadQueue?
    @Published private(set) var isWatching = false
    @Published private(set) var isScanning = false
    @Published private(set) var filesScanned = 0
    /// (done, total) while a removal pass runs; nil otherwise.
    @Published private(set) var evictProgress: (done: Int, total: Int)?
    /// (done, total) while perceptual video dedupe checks frames; nil otherwise.
    @Published private(set) var dedupeProgress: (done: Int, total: Int)?
    @Published private(set) var isDeduping = false
    @Published private(set) var lastDedupeOutcome: DedupeOutcome?
    /// What the user asked for while `state == .sweeping`.
    @Published private(set) var activeTrigger: SweepOutcome.Trigger?
    /// Undo what iCloud downloads by itself, and cancel its queue, without a
    /// button press. Persisted.
    @Published var watchdogEnabled: Bool {
        didSet {
            guard watchdogEnabled != oldValue else { return }
            defaults.set(watchdogEnabled, forKey: Self.watchdogKey)
            engine?.setWatchdog(watchdogEnabled)
        }
    }
    /// Compare local video frames by visual quality and move worse duplicates to Trash
    /// before iCloud uploads them. Defaults to on.
    @Published var autoDedupeEnabled: Bool {
        didSet {
            guard autoDedupeEnabled != oldValue else { return }
            defaults.set(autoDedupeEnabled, forKey: Self.autoDedupeKey)
            engine?.setAutoDedupe(autoDedupeEnabled)
        }
    }

    /// Filled while something is still stored locally, outline once the Drive
    /// is fully offloaded.
    var menuBarSymbol: String { (stats?.localBytes ?? 0) > 0 ? "icloud.fill" : "icloud" }
    /// Colored symbol + semantic tone for the macOS menu bar and header badge.
    var menuBarBadge: MenuBarBadge {
        if case .unavailable = state {
            return MenuBarBadge(symbol: "xmark.icloud.fill", tone: .error)
        }
        if case .blocked = state {
            return MenuBarBadge(symbol: "exclamationmark.icloud.fill", tone: .attention)
        }
        if let queued = queuedBytes, queued > 0 {
            return MenuBarBadge(symbol: "icloud.and.arrow.down.fill", tone: .attention)
        }
        if stats?.holds.contains(where: { $0.reason == .uploadFailed || $0.reason == .conflicted }) == true {
            return MenuBarBadge(symbol: "exclamationmark.icloud.fill", tone: .error)
        }
        if isUploadingNow {
            return MenuBarBadge(symbol: "icloud.and.arrow.up.fill", tone: .uploading)
        }
        if let stats {
            if stats.localFileCount == 0 {
                return MenuBarBadge(symbol: "checkmark.icloud.fill", tone: .clear)
            }
            if !stats.uploadStateKnown || stats.evictableFileCount > 0 {
                return MenuBarBadge(symbol: "icloud.fill", tone: .attention)
            }
            return MenuBarBadge(symbol: "checkmark.icloud.fill", tone: .clear)
        }
        return MenuBarBadge(symbol: "icloud", tone: .neutral)
    }
    var folders: [FolderUsage] { stats?.folders ?? [] }
    var isBusy: Bool { state == .sweeping }
    var localBytes: Int64? { stats?.localBytes }
    var lastRunSummary: String? { lastOutcome?.summary }
    var blockedExplanation: String? { stats?.blockedExplanation }
    /// Bytes bird still intends to download; nil when unknown or none.
    var queuedBytes: Int64? {
        guard let pending = queue.pendingBytes, pending > 0 else { return nil }
        return pending
    }
    /// Orphaned bird upload cache bytes above the cleanup threshold; nil when below.
    var cleanableClonedFilesBytes: Int64? {
        guard let bytes = storage?.clonedFilesBytes, bytes >= ClonedFilesCleanup.defaultMinimumBytes else { return nil }
        return bytes
    }
    var clonedFilesAccessDenied: Bool { storage?.clonedFilesAccessDenied ?? false }
    var isUploadingNow: Bool {
        if let uploadProgress, !uploadProgress.isEmpty { return true }
        return stats?.holds.contains { $0.reason == .uploading } == true
    }
    var hasRemovableFiles: Bool {
        guard let stats else { return false }
        return stats.uploadStateKnown ? stats.evictableFileCount > 0 : stats.localFileCount > 0
    }
    var removableBytes: Int64 {
        guard let stats else { return 0 }
        return stats.uploadStateKnown ? stats.evictableBytes : stats.localBytes
    }
    var appVersionText: String {
        guard let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !v.isEmpty else { return "" }
        return "v\(v)"
    }

    /// Short, non-repetitive status line for the popover. Avoids restating the
    /// breakdown rows when nothing was freed because files are still uploading.
    var compactFeedback: String? {
        guard let outcome = lastOutcome else { return nil }
        switch outcome.trigger {
        case .automatic:
            return nil
        case .cleanCache:
            return outcome.clonedFiles?.summary
        case .cancelQueue:
            return outcome.queue?.summary
        case .watchdog:
            var parts: [String] = []
            if outcome.evictedCount > 0 {
                parts.append("Freed \(Self.byteText(outcome.freedBytes)) automatically.")
            }
            if let q = outcome.queue, case .cancelled(let bytes) = q.verdict {
                parts.append("Stopped \(Self.byteText(bytes)) download.")
            }
            if let d = outcome.dedupe, d.trashedCount > 0 {
                parts.append(d.summary)
            }
            if let c = outcome.clonedFiles, case .cleaned(let bytes, _, _, _) = c.verdict {
                parts.append("Cleared \(Self.byteText(bytes)) temp files.")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        case .manual, .headless:
            var parts: [String] = []
            if outcome.evictedCount > 0 {
                parts.append("Freed \(Self.byteText(outcome.freedBytes)) from \(SweepOutcome.fileText(outcome.evictedCount)).")
            }
            if let d = outcome.dedupe, d.trashedCount > 0 {
                parts.append(d.summary)
            }
            if let q = outcome.queue, case .cancelled(let bytes) = q.verdict {
                parts.append("Stopped \(Self.byteText(bytes)) download.")
            } else if let q = outcome.queue, case .reduced = q.verdict {
                parts.append(q.summary)
            } else if let q = outcome.queue, case .unchanged = q.verdict {
                parts.append(q.summary)
            }
            if let cacheNote = outcome.clonedFiles?.detailForSweepSummary {
                parts.append(cacheNote)
            }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }
    }

    func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }

    nonisolated static func byteText(_ bytes: Int64) -> String { ByteText.string(bytes) }

    private let engineFactory: @MainActor () -> any CloudDriveMonitoring
    private let storageReader: @Sendable () -> StorageGauge
    private let videoProbe: VideoProbe
    private let videoManifestStore: VideoManifestStore
    private let defaults: UserDefaults
    private var engine: (any CloudDriveMonitoring)?
    private var engineTask: Task<Void, Never>?
    private var dedupeTask: Task<Void, Never>?
    private var isRefreshingStorage = false
    private var sweepContinuations: [CheckedContinuation<Void, Never>] = []

    init(
        engineFactory: @escaping @MainActor () -> any CloudDriveMonitoring = { CloudDriveEngine() },
        storageReader: @escaping @Sendable () -> StorageGauge = { StorageGauge.read() },
        videoProbe: VideoProbe = .live,
        videoManifestStore: VideoManifestStore = .live,
        initialStats: DriveStats? = CloudDriveEngine.loadStats(),
        defaults: UserDefaults = .standard
    ) {
        self.engineFactory = engineFactory
        self.storageReader = storageReader
        self.videoProbe = videoProbe
        self.videoManifestStore = videoManifestStore
        self.defaults = defaults
        watchdogEnabled = defaults.bool(forKey: Self.watchdogKey)
        autoDedupeEnabled = defaults.object(forKey: Self.autoDedupeKey) == nil
            ? true
            : defaults.bool(forKey: Self.autoDedupeKey)
        // Last known footprint, so the menu opens on a number rather than a
        // spinner while the first walk runs.
        stats = initialStats
    }

    /// Called once from the app scene. Nothing runs from `init`, so tests
    /// never touch the file system.
    func activate() {
        guard engine == nil else { return }
        refreshStorage()
        startEngine()
    }

    // MARK: - Actions

    /// The "Remove From This Mac" button: removal pass, then the queue, then orphaned upload cache.
    func startSweep() { request(.manual) }

    /// Evicts local copies inside one top-level iCloud Drive folder.
    func evictFolder(_ name: String) {
        guard state != .sweeping, let engine else { return }
        guard CloudDriveEngine.isEvictionPermitted else {
            state = .blocked(message: CloudDriveEngine.replicatedModeAdvice)
            return
        }
        state = .sweeping
        activeTrigger = .manual
        evictProgress = nil
        engine.requestFolderEvict(folderName: name)
    }

    /// Reveals one top-level iCloud Drive folder in Finder.
    func revealFolderInFinder(_ name: String) {
        let url = CloudDriveEngine.iCloudDriveRootURL.appendingPathComponent(name, isDirectory: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// The "Cancel downloads" button: the queue alone, local copies stay.
    func cancelQueue() { request(.cancelQueue) }

    /// The "Clean" button for orphaned `bird` `ClonedFiles` cache: leaves Drive copies alone.
    func cleanClonedFiles() { request(.cleanCache) }

    /// Lets the user choose a local folder and removes lower-quality duplicate videos to Trash.
    func pickAndDedupeFolder() {
        guard !isDeduping else { return }
        NSApplication.shared.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Check Videos"
        panel.message = "Choose a folder to find duplicate videos and keep only the highest quality."
        if panel.runModal() == .OK, let url = panel.url {
            dedupeFolder(url)
        }
    }

    /// Perceptually deduplicates local videos inside `url` (keeping best quality, Trashing losers).
    func dedupeFolder(_ url: URL) {
        guard !isDeduping else { return }
        isDeduping = true
        dedupeProgress = nil
        let probe = videoProbe
        let store = videoManifestStore
        let folderPath = url.path
        dedupeTask = Task.detached(priority: .utility) { [weak self] in
            let paths = VideoDedupe.collectLocalVideos(in: folderPath)
            let outcome = VideoDedupe.run(
                localPaths: paths,
                probe: probe,
                manifestStore: store,
                shouldContinue: { !Task.isCancelled },
                progress: { done, total in
                    Task { @MainActor [weak self] in
                        self?.dedupeProgress = (done, total)
                    }
                }
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isDeduping = false
                self.dedupeProgress = nil
                self.lastDedupeOutcome = outcome
                self.refreshStorage()
            }
        }
    }

    /// Test hook: awaits completion of any in-flight folder dedupe.
    func waitForDedupe() async {
        await dedupeTask?.value
    }

    private func request(_ trigger: SweepOutcome.Trigger) {
        guard state != .sweeping, let engine else { return }
        // Checked before anything spins: a Drive eviction pass macOS will refuse
        // on every item has no reason to start. Cleaning bird's orphaned MMCS
        // upload cache does not depend on Optimise Mac Storage.
        if trigger != .cleanCache {
            guard CloudDriveEngine.isEvictionPermitted else {
                state = .blocked(message: CloudDriveEngine.replicatedModeAdvice)
                return
            }
        }
        // Only enter the busy state once the engine is live; otherwise no
        // event can ever arrive to clear the spinner.
        guard isWatching else {
            state = .unavailable(message: "Still starting up. Try again in a moment.")
            return
        }
        state = .sweeping
        activeTrigger = trigger
        evictProgress = nil
        engine.requestSweep(trigger: trigger)
    }

    /// Re-measures without removing anything.
    func refresh() {
        refreshStorage()
        guard state != .sweeping else { return }
        startEngine()
    }

    /// Reads the queue once more; the menu calls this when it opens.
    func refreshQueue() {
        engine?.requestQueueRefresh()
    }

    /// Coalesced storage refresh (real free, purgeable, ClonedFiles, snapshots, quota).
    func refreshStorage() {
        guard !isRefreshingStorage else { return }
        isRefreshingStorage = true
        let reader = storageReader
        Task.detached(priority: .utility) {
            let gauge = reader()
            await MainActor.run {
                self.storage = gauge
                self.isRefreshingStorage = false
            }
        }
    }

    /// Test hook: resumes once the in-flight sweep reports back.
    func waitForCurrentSweep() async {
        guard state == .sweeping else { return }
        await withCheckedContinuation { sweepContinuations.append($0) }
    }

    // MARK: - Engine plumbing

    private func startEngine() {
        engineTask?.cancel()
        engine?.stop()
        isWatching = false
        isScanning = true
        filesScanned = 0

        let engine = engineFactory()
        self.engine = engine
        engine.setWatchdog(watchdogEnabled)
        engine.setAutoDedupe(autoDedupeEnabled)
        let stream = engine.start()
        engineTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                apply(event)
            }
        }
        engine.requestQueueRefresh()
    }

    private func apply(_ event: DriveEvent) {
        switch event {
        case .watching:
            isWatching = true
        case .scanning(let filesSeen):
            isScanning = true
            filesScanned = filesSeen
        case .stats(let stats):
            isScanning = false
            self.stats = stats
        case .evicting(let done, let total):
            dedupeProgress = nil
            evictProgress = (done, total)
        case .deduping(let done, let total):
            dedupeProgress = (done, total)
        case .queue(let reading):
            queue = reading.map(QueueReading.known) ?? .unreadable
        case .upload(let upload):
            uploadProgress = upload
        case .sweepFinished(let outcome):
            isScanning = false
            evictProgress = nil
            if !isDeduping { dedupeProgress = nil }
            if let d = outcome.dedupe, d.trashedCount > 0 { lastDedupeOutcome = d }
            stats = outcome.stats
            refreshStorage()
            switch outcome.trigger {
            case .automatic:
                // A census keeps the numbers current but must not relabel the
                // button as though the user had asked for a run.
                return
            case .watchdog:
                // Nobody pressed anything; the outcome is shown, the button
                // keeps whatever state it had.
                lastOutcome = outcome
                return
            case .manual, .headless, .cancelQueue, .cleanCache:
                break
            }
            lastOutcome = outcome
            activeTrigger = nil
            if case .blocked = state {} else if case .unavailable = state {} else { state = .finished }
            resumeSweepWaiters()
        case .blocked(let message):
            isScanning = false
            state = .blocked(message: message)
            activeTrigger = nil
            resumeSweepWaiters()
        case .unavailable(let message):
            isScanning = false
            isWatching = false
            state = .unavailable(message: message)
            activeTrigger = nil
            resumeSweepWaiters()
        case .stopped:
            isWatching = false
            resumeSweepWaiters()
        }
    }

    private func resumeSweepWaiters() {
        let waiters = sweepContinuations
        sweepContinuations.removeAll()
        waiters.forEach { $0.resume() }
    }
}
