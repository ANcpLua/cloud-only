import CoreServices
import Foundation

enum DriveEvent: Sendable {
    /// The Drive is configured so eviction can never succeed.
    case blocked(String)
    case watching
    case scanning(filesSeen: Int)
    case stats(DriveStats)
    /// Removal progress, so the UI shows a count instead of a bare spinner.
    case evicting(done: Int, total: Int)
    /// Perceptual video dedupe progress before upload/eviction.
    case deduping(done: Int, total: Int)
    case sweepFinished(SweepOutcome)
    /// A fresh reading of bird's download queue; nil when it could not be read.
    case queue(DownloadQueue?)
    /// A fresh reading of bird's active upload progress; nil when idle or unreadable.
    case upload(DownloadQueue?)
    case unavailable(String)
    case stopped
}

protocol CloudDriveMonitoring: AnyObject, Sendable {
    func start() -> AsyncStream<DriveEvent>
    /// Runs a full pass. Returns immediately; results arrive on the stream.
    func requestSweep(trigger: SweepOutcome.Trigger)
    /// Evicts local copies inside one top-level iCloud Drive folder.
    func requestFolderEvict(folderName: String)
    /// Reads the queue once; the reading arrives as `.queue`.
    func requestQueueRefresh()
    /// With the watchdog on, anything iCloud downloads by itself is removed
    /// again shortly afterwards and its queue is cancelled.
    func setWatchdog(_ enabled: Bool)
    /// With auto-dedupe on, local duplicate videos in iCloud Drive are compared
    /// at the decoded frame layer and worse copies are moved to Trash before upload.
    func setAutoDedupe(_ enabled: Bool)
    func stop()
}

/// Where the index lives between launches. Injected so a test never reads
/// or overwrites the real one.
struct IndexStore: Sendable {
    var load: @Sendable () -> IndexSnapshot?
    var save: @Sendable (IndexSnapshot) -> Void

    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("CloudOnly", isDirectory: true)
    }

    /// Application Support, deliberately outside iCloud Drive: an index living
    /// in the thing it indexes would become its own eviction target.
    static let live = file(at: supportDirectory.appendingPathComponent("index.json"))

    static func file(at url: URL) -> IndexStore {
        IndexStore(
            load: {
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode(IndexSnapshot.self, from: data)
            },
            save: { snapshot in
                guard let data = try? JSONEncoder().encode(snapshot) else { return }
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            })
    }

    static let none = IndexStore(load: { nil }, save: { _ in })
}

/// Watches iCloud Drive, remembers what it stores locally, and on request
/// removes the local copies iCloud has confirmed it already holds.
///
/// Two rules keep this cheap enough to run at login:
/// 1. The census is `stat(2)` only (`DriveScanner`). Asking Foundation for
///    ubiquitous resource values costs an XPC round trip per item.
/// 2. The index is persisted and replayed: a warm launch loads the snapshot
///    and lets FSEvents deliver only what changed since.
///
/// iCloud is consulted by `Sweep` and `QueueCancel` alone, for the
/// materialized handful, and only when removal is requested: by the button,
/// by `--sweep`, or by the watchdog once iCloud has downloaded something on
/// its own. All mutable state is confined to `queue`.
final class CloudDriveEngine: CloudDriveMonitoring, @unchecked Sendable {
    private let rootURL: URL
    private let cloud: Cloud
    private let store: IndexStore
    private let excludedPaths: [String]
    /// How long after the last landing the watchdog acts. bird lands files
    /// one at a time with gaps; a pass per file would be a pass per minute.
    private let watchdogDelay: TimeInterval
    /// The longest a pass may be put off by further landings. Right after
    /// iCloud Drive is switched on files land seconds apart for minutes, and
    /// an uncapped debounce would wait for the whole batch.
    private let watchdogMaxWait: TimeInterval
    /// How often the watchdog reads the queue on its own. bird re-queues
    /// within minutes of a cancel and nothing lands until the first file is
    /// through; a reading costs one short-circuited `fileproviderctl dump`.
    private let queuePollInterval: TimeInterval
    /// How often the watchdog compares the index with the disk. Events are the
    /// fast path; the census is what holds when one is missing.
    private let censusInterval: TimeInterval
    private let clonedFilesGate: ClonedFilesCooldownGate
    private let clonedFilesMinBytes: Int64
    private let watchdogCacheCheckInterval: TimeInterval
    private let videoProbe: VideoProbe
    private let videoManifestStore: VideoManifestStore
    private let dedupeMinAgeSeconds: TimeInterval
    private let now: @Sendable () -> Date

    private let queue = DispatchQueue(label: "cloud-only.drive-engine", qos: .utility)
    /// Dedicated single-flight queue for `fileproviderctl dump -l` activity reads
    /// (~0.26s) so live upload/download progress never freezes behind a scan or sweep.
    private let activityQueue = DispatchQueue(label: "cloud-only.activity", qos: .utility)
    private let activityLock = NSLock()
    private var activityInFlight = false
    private var activeContinuation: AsyncStream<DriveEvent>.Continuation?
    private var stream: FSEventStreamRef?
    private var continuation: AsyncStream<DriveEvent>.Continuation?

    private var snapshot = IndexSnapshot()
    private var holds: [String: Hold] = [:]
    /// True once a removal pass has asked iCloud this session.
    private var uploadStateResolved = false
    private var isRunning = false
    private var pendingSave = false
    private var watchdogEnabled = false
    private var autoDedupeEnabled = false
    /// Bumped on every landing; a scheduled pass only fires if it is still
    /// the latest, so a burst of landings yields one pass.
    private var watchdogGeneration = 0
    /// When the pending pass runs even if landings continue; nil with none pending.
    private var watchdogDue: DispatchTime?
    /// One poll chain at a time, however often the switch is flipped.
    private var pollArmed = false
    /// Throttles watchdog `ClonedFiles` checks so repeated landings never poll `brctl status`.
    private var lastWatchdogCacheCheck: Date?
    private var lastCensus: Date?

    init(
        rootURL: URL = CloudDriveEngine.iCloudDriveRootURL,
        cloud: Cloud = .live,
        store: IndexStore = .live,
        watchdogDelay: TimeInterval = 30,
        watchdogMaxWait: TimeInterval = 60,
        queuePollInterval: TimeInterval = 60,
        censusInterval: TimeInterval = 600,
        clonedFilesGate: ClonedFilesCooldownGate = ClonedFilesCooldownGate(),
        clonedFilesMinBytes: Int64 = ClonedFilesCleanup.defaultMinimumBytes,
        watchdogCacheCheckInterval: TimeInterval = 600,
        videoProbe: VideoProbe = .live,
        videoManifestStore: VideoManifestStore = .live,
        dedupeMinAgeSeconds: TimeInterval = 3,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        // FSEvents reports resolved paths (/private/var, not /var); the index
        // keys and the prefix check must use the same spelling.
        self.rootURL = URL(fileURLWithPath: DriveScanner.realPath(rootURL.path), isDirectory: true)
        self.cloud = cloud
        self.store = store
        self.watchdogDelay = watchdogDelay
        self.watchdogMaxWait = watchdogMaxWait
        self.queuePollInterval = queuePollInterval
        self.censusInterval = censusInterval
        self.clonedFilesGate = clonedFilesGate
        self.clonedFilesMinBytes = clonedFilesMinBytes
        self.watchdogCacheCheckInterval = watchdogCacheCheckInterval
        self.videoProbe = videoProbe
        self.videoManifestStore = videoManifestStore
        self.dedupeMinAgeSeconds = dedupeMinAgeSeconds
        self.now = now
        excludedPaths = [Bundle.main.bundlePath]
    }

    static var iCloudDriveRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    }

    /// With Optimise Mac Storage off the domain is replicated: macOS keeps
    /// every file local and refuses all eviction with -2008. A pass in that
    /// state cannot free one byte, so the app says so instead of trying.
    static var isEvictionPermitted: Bool {
        guard let defaults = UserDefaults(suiteName: "com.apple.bird"),
              defaults.object(forKey: "optimize-storage") != nil else { return true }
        return defaults.bool(forKey: "optimize-storage")
    }

    static let replicatedModeAdvice = "iCloud Drive is set to keep every file on this Mac, so macOS refuses to remove any of them. Turn on System Settings > Apple Account > iCloud > iCloud Drive > Optimise Mac Storage, then run this again."

    // MARK: - Lifecycle

    func start() -> AsyncStream<DriveEvent> {
        AsyncStream { continuation in
            activityLock.withLock {
                if self.activeContinuation == nil {
                    self.activeContinuation = continuation
                }
            }
            continuation.onTermination = { [weak self] _ in self?.stop() }
            queue.async { self.startOnQueue(continuation) }
        }
    }

    func stop() { queue.async { self.stopOnQueue() } }

    func requestSweep(trigger: SweepOutcome.Trigger) {
        queue.async {
            guard self.isRunning else { return }
            let outcome = self.performSweep(trigger: trigger)
            self.continuation?.yield(.sweepFinished(outcome))
        }
    }

    func requestFolderEvict(folderName: String) {
        queue.async {
            guard self.isRunning else { return }
            let outcome = self.performFolderEvict(folderName: folderName)
            self.continuation?.yield(.sweepFinished(outcome))
        }
    }

    func requestQueueRefresh() {
        let shouldStart = activityLock.withLock { () -> Bool in
            guard activeContinuation != nil, !activityInFlight else { return false }
            activityInFlight = true
            return true
        }
        guard shouldStart else { return }
        activityQueue.async { [weak self] in
            self?.readQueueOffMainEngine()
        }
    }

    func setWatchdog(_ enabled: Bool) {
        queue.async {
            let wasEnabled = self.watchdogEnabled
            self.watchdogEnabled = enabled
            guard enabled, !wasEnabled, self.isRunning else { return }
            // Switching it on while copies already sit here is itself a landing.
            if !self.snapshot.entries.isEmpty { self.scheduleWatchdog() }
            self.scheduleQueuePoll()
        }
    }

    func setAutoDedupe(_ enabled: Bool) {
        queue.async {
            self.autoDedupeEnabled = enabled
        }
    }

    /// One pass without the stream: census, then removal (or cache cleanup alone). Used by `--sweep` / `--clean-cache`.
    func sweepSynchronously(trigger: SweepOutcome.Trigger) -> SweepOutcome {
        queue.sync {
            isRunning = true
            defer { isRunning = false }
            if trigger == .cleanCache {
                return performSweep(trigger: .cleanCache)
            }
            snapshot = IndexSnapshot(volumeUUID: DriveScanner.volumeUUID(for: rootURL.path))
            let census = performSweep(trigger: .automatic)
            guard trigger != .automatic, rootExists else { return census }
            return performSweep(trigger: trigger)
        }
    }

    /// Warm path: load the snapshot, publish it at once, let FSEvents replay
    /// the gap. Cold path: one stat census, which costs seconds.
    private func startOnQueue(_ continuation: AsyncStream<DriveEvent>.Continuation) {
        guard !isRunning else { continuation.finish(); return }
        isRunning = true
        self.continuation = continuation
        activityLock.withLock { self.activeContinuation = continuation }
        continuation.yield(.watching)

        let volumeUUID = DriveScanner.volumeUUID(for: rootURL.path)
        if let loaded = store.load(), loaded.version == IndexSnapshot.currentVersion,
           loaded.lastEventID != 0, loaded.volumeUUID != nil, loaded.volumeUUID == volumeUUID {
            snapshot = loaded
            yieldStats()
            startStream(since: FSEventStreamEventId(loaded.lastEventID))
            // Copies the last run left behind produce no landing in this one.
            if watchdogEnabled, !snapshot.entries.isEmpty { scheduleWatchdog() }
        } else {
            snapshot = IndexSnapshot(volumeUUID: volumeUUID)
            let outcome = performSweep(trigger: .automatic)
            startStream(since: FSEventStreamEventId(kFSEventStreamEventIdSinceNow))
            continuation.yield(.sweepFinished(outcome))
        }
        if watchdogEnabled { scheduleQueuePoll() }
    }

    private func stopOnQueue() {
        guard isRunning else { return }
        isRunning = false
        tearDownStream()
        store.save(snapshot)
        activityLock.withLock { self.activeContinuation = nil }
        continuation?.yield(.stopped)
        continuation?.finish()
        continuation = nil
    }

    // MARK: - FSEvents

    private func startStream(since: FSEventStreamEventId) {
        var context = FSEventStreamContext()
        // The stream keeps a strong reference for its whole life; an unretained
        // pointer could fire into a freed object.
        context.info = Unmanaged.passRetained(self).toOpaque()
        context.release = { pointer in
            guard let pointer else { return }
            Unmanaged<CloudDriveEngine>.fromOpaque(pointer).release()
        }
        let flags = FSEventStreamCreateFlags(
            UInt32(kFSEventStreamCreateFlagUseCFTypes)
                | UInt32(kFSEventStreamCreateFlagFileEvents)
                | UInt32(kFSEventStreamCreateFlagNoDefer))

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, count, paths, flags, ids in
                guard let info else { return }
                let engine = Unmanaged<CloudDriveEngine>.fromOpaque(info).takeUnretainedValue()
                let list = Unmanaged<NSArray>.fromOpaque(paths).takeUnretainedValue().compactMap { $0 as? String }
                engine.handle(paths: list, flags: (0..<count).map { flags[$0] }, ids: (0..<count).map { ids[$0] })
            },
            &context, [rootURL.path] as CFArray, since, 2.0, flags
        ) else {
            Unmanaged<CloudDriveEngine>.fromOpaque(context.info!).release()
            return
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    private func tearDownStream() {
        guard let stream else { return }
        FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func handle(paths: [String], flags: [FSEventStreamEventFlags], ids: [FSEventStreamEventId]) {
        guard isRunning else { return }
        let fullRescan = FSEventStreamEventFlags(
            UInt32(kFSEventStreamEventFlagUserDropped)
                | UInt32(kFSEventStreamEventFlagKernelDropped)
                | UInt32(kFSEventStreamEventFlagEventIdsWrapped))
        let subtreeRescan = FSEventStreamEventFlags(UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        // A folder moved in or out, or a package iCloud puts in place, is one
        // event for the folder and none for the files in it.
        let movedFolder = FSEventStreamEventFlags(
            UInt32(kFSEventStreamEventFlagItemRenamed) | UInt32(kFSEventStreamEventFlagItemIsDir))

        var changed = false
        var landed = false
        for (offset, path) in paths.enumerated() {
            // Record the id actually processed; the global counter runs ahead.
            if offset < ids.count { snapshot.lastEventID = max(snapshot.lastEventID, UInt64(ids[offset])) }
            let eventFlags = offset < flags.count ? flags[offset] : 0
            if eventFlags & fullRescan != 0 {
                continuation?.yield(.sweepFinished(performSweep(trigger: .automatic)))
                return
            }
            if eventFlags & subtreeRescan != 0 || eventFlags & movedFolder == movedFolder {
                if !isWithinRoot(path) || path == rootURL.path {
                    continuation?.yield(.sweepFinished(performSweep(trigger: .automatic)))
                    return
                }
                guard !isExcluded(path), !hasHiddenComponent(path), !hasSkippedComponent(path) else { continue }
                let subtreeResult = rescanSubtree(path)
                changed = subtreeResult.changed || changed
                landed = subtreeResult.landed || landed
                continue
            }
            guard isWithinRoot(path), !isExcluded(path), !hasHiddenComponent(path), !hasSkippedComponent(path) else { continue }
            let change = refresh(path)
            changed = change != .none || changed
            landed = change == .landed || landed
        }
        if changed { yieldStats(); scheduleSave() }
        if landed, watchdogEnabled { scheduleWatchdog() }
    }

    /// Rescans a single subdirectory when FSEvents sets `MustScanSubDirs` on a
    /// child path, avoiding a full iCloud Drive crawl for localized bursts.
    private func rescanSubtree(_ dirPath: String) -> (changed: Bool, landed: Bool) {
        let prefix = dirPath + "/"
        let previousKeys = snapshot.entries.keys.filter { $0 == dirPath || $0.hasPrefix(prefix) }
        let previousSet = Set(previousKeys)
        let fresh = DriveScanner.scan(
            root: dirPath,
            shouldContinue: { [weak self] in self?.isRunning ?? false }
        )
        var changed = false
        for key in previousKeys {
            holds.removeValue(forKey: key)
            if fresh[key] == nil {
                snapshot.entries.removeValue(forKey: key)
                changed = true
            }
        }
        var landed = false
        for (path, entry) in fresh {
            if snapshot.entries[path] != entry {
                snapshot.entries[path] = entry
                changed = true
            }
            if !previousSet.contains(path) {
                landed = true
            }
        }
        if changed { snapshot.scannedAt = Date() }
        return (changed, landed)
    }

    private func hasSkippedComponent(_ path: String) -> Bool {
        path.dropFirst(rootURL.path.count).split(separator: "/").contains { $0 == "node_modules" }
    }

    private enum Change: Equatable { case none, changed, landed, gone }

    /// Re-stats one path. No iCloud involvement. `.landed` is a file that
    /// occupied nothing a moment ago and does now: a download finished, or a
    /// new file was saved here. The removal pipeline tells those apart.
    private func refresh(_ path: String) -> Change {
        holds.removeValue(forKey: path)
        let known = snapshot.entries[path]
        guard let entry = DriveScanner.entry(at: path) else {
            return snapshot.entries.removeValue(forKey: path) != nil ? .gone : .none
        }
        guard known != entry else { return .none }
        snapshot.entries[path] = entry
        return known == nil ? .landed : .changed
    }

    // MARK: - Watchdog

    /// Reads sync activity on `activityQueue` so live upload/download progress
    /// stays responsive even while `queue` runs a scan, dedupe, or sweep.
    private func readQueueOffMainEngine() {
        defer { activityLock.withLock { self.activityInFlight = false } }
        let activity = cloud.readSyncActivity()
        let active = activityLock.withLock { self.activeContinuation }
        guard let active else { return }
        active.yield(.queue(activity?.download))
        active.yield(.upload(activity.flatMap { $0.upload.isEmpty ? nil : $0.upload }))
        if let download = activity?.download, !download.isEmpty {
            queue.async { [weak self] in
                guard let self, isRunning, watchdogEnabled else { return }
                scheduleWatchdog()
            }
        }
    }

    private func scheduleQueuePoll() {
        guard !pollArmed else { return }
        pollArmed = true
        queue.asyncAfter(deadline: .now() + queuePollInterval) { [weak self] in
            guard let self else { return }
            pollArmed = false
            guard isRunning, watchdogEnabled else { return }
            requestQueueRefresh()
            if lastCensus.map({ now().timeIntervalSince($0) >= censusInterval }) ?? true {
                continuation?.yield(.sweepFinished(performSweep(trigger: .automatic)))
            }
            if hasRetryableUploadHolds || shouldReclaimClonedFilesOnPoll() {
                scheduleWatchdog()
            }
            scheduleQueuePoll()
        }
    }

    private var hasRetryableUploadHolds: Bool {
        holds.values.contains { $0.reason == .uploading || $0.reason == .notUploaded }
    }

    private func shouldReclaimClonedFilesOnPoll() -> Bool {
        let current = now()
        if let last = lastWatchdogCacheCheck, current.timeIntervalSince(last) < watchdogCacheCheckInterval {
            return false
        }
        let bytes = cloud.clonedFilesTargets().reduce(Int64(0)) { $0 + $1.totalBytes }
        return bytes >= clonedFilesMinBytes
    }

    private func scheduleWatchdog() {
        watchdogGeneration += 1
        let generation = watchdogGeneration
        let due = watchdogDue ?? .now() + watchdogMaxWait
        watchdogDue = due
        queue.asyncAfter(deadline: min(.now() + watchdogDelay, due)) { [weak self] in
            // No block is scheduled later than `due`, so the latest one always
            // runs by then.
            guard let self, generation == watchdogGeneration else { return }
            watchdogDue = nil
            guard isRunning, watchdogEnabled else { return }
            continuation?.yield(.sweepFinished(performSweep(trigger: .watchdog)))
        }
    }

    // MARK: - Sweep

    private var rootExists: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// `.automatic` is the census: refresh the index by stat, remove nothing.
    /// `.cancelQueue` touches the queue alone. Anything else runs the removal
    /// pipeline over the index as it stands (FSEvents has kept it current, so
    /// no walk is needed) and then the queue.
    @discardableResult
    private func performSweep(trigger: SweepOutcome.Trigger) -> SweepOutcome {
        guard isRunning else { return SweepOutcome(trigger: trigger) }
        if trigger == .cleanCache {
            let cacheOutcome = ClonedFilesCleanup.run(
                cloud: cloud,
                gate: clonedFilesGate,
                minimumBytes: clonedFilesMinBytes,
                shouldContinue: { [weak self] in self?.isRunning ?? false }
            )
            return SweepOutcome(trigger: .cleanCache, stats: currentStats(), clonedFiles: cacheOutcome)
        }
        guard rootExists else {
            continuation?.yield(.unavailable("iCloud Drive isn't available at \(rootURL.path)."))
            return SweepOutcome(trigger: trigger)
        }
        holds.removeAll(keepingCapacity: true)

        if trigger == .automatic {
            snapshot.entries = DriveScanner.scan(
                root: rootURL.path,
                shouldContinue: { [weak self] in self?.isRunning ?? false },
                progress: { [weak self] seen in self?.continuation?.yield(.scanning(filesSeen: seen)) })
            snapshot.scannedAt = Date()
            lastCensus = now()
            snapshot.lastEventID = UInt64(FSEventsGetCurrentEventId())
            uploadStateResolved = false
            yieldStats()
            store.save(snapshot)
            // A walk cannot say which files landed, only what is local now.
            if watchdogEnabled, !snapshot.entries.isEmpty { scheduleWatchdog() }
            return SweepOutcome(trigger: trigger, stats: currentStats())
        }

        guard Self.isEvictionPermitted else {
            continuation?.yield(.blocked(Self.replicatedModeAdvice))
            return SweepOutcome(trigger: trigger, stats: currentStats())
        }

        var results: [ItemResult] = []
        var dedupeOutcome: DedupeOutcome?
        if trigger.removesFiles {
            if autoDedupeEnabled {
                let videoPaths = snapshot.entries.keys.filter(VideoDedupe.isVideoPath).sorted()
                if !videoPaths.isEmpty {
                    let outcome = VideoDedupe.run(
                        localPaths: videoPaths,
                        probe: videoProbe,
                        manifestStore: videoManifestStore,
                        minAgeSeconds: dedupeMinAgeSeconds,
                        now: now,
                        shouldContinue: { [weak self] in self?.isRunning ?? false },
                        progress: { [weak self] done, total in
                            self?.continuation?.yield(.deduping(done: done, total: total))
                        }
                    )
                    for decision in outcome.decisions where decision.trashed {
                        snapshot.entries.removeValue(forKey: decision.trashedPath)
                    }
                    dedupeOutcome = outcome
                }
            }
            results = Sweep.run(
                snapshot.entries, root: rootURL.path, cloud: cloud,
                shouldContinue: { [weak self] in self?.isRunning ?? false },
                progress: { [weak self] done, total in self?.continuation?.yield(.evicting(done: done, total: total)) })
            for result in results {
                switch result {
                case .evicted(let path, _, _), .vanished(let path): snapshot.entries.removeValue(forKey: path)
                case .held(let path, let hold): holds[path] = hold
                }
            }
            uploadStateResolved = true
            store.save(snapshot)
        }
        let queueOutcome = QueueCancel.run(root: rootURL.path, cloud: cloud,
                                           shouldContinue: { [weak self] in self?.isRunning ?? false })
        continuation?.yield(.queue(queueOutcome.after))
        var cacheOutcome: ClonedFilesOutcome?
        if trigger.removesFiles {
            let allowCacheCheck: Bool
            if trigger == .watchdog {
                let current = now()
                if let last = lastWatchdogCacheCheck, current.timeIntervalSince(last) < watchdogCacheCheckInterval {
                    allowCacheCheck = false
                } else {
                    lastWatchdogCacheCheck = current
                    allowCacheCheck = true
                }
            } else {
                allowCacheCheck = true
            }
            if allowCacheCheck {
                cacheOutcome = ClonedFilesCleanup.run(
                    cloud: cloud,
                    gate: clonedFilesGate,
                    minimumBytes: clonedFilesMinBytes,
                    shouldContinue: { [weak self] in self?.isRunning ?? false }
                )
            }
        }
        return SweepOutcome(trigger: trigger, results: results, stats: currentStats(),
                            queue: queueOutcome, clonedFiles: cacheOutcome, dedupe: dedupeOutcome)
    }

    private func performFolderEvict(folderName: String) -> SweepOutcome {
        guard rootExists else {
            continuation?.yield(.unavailable("iCloud Drive isn't available at \(rootURL.path)."))
            return SweepOutcome(trigger: .manual)
        }
        guard Self.isEvictionPermitted else {
            continuation?.yield(.blocked(Self.replicatedModeAdvice))
            return SweepOutcome(trigger: .manual, stats: currentStats())
        }
        let folderPath = (rootURL.path as NSString).appendingPathComponent(folderName)
        let prefix = folderPath + "/"
        let folderEntries = snapshot.entries.filter { $0.key.hasPrefix(prefix) }
        for key in folderEntries.keys { holds.removeValue(forKey: key) }

        var results = Sweep.run(
            folderEntries, root: rootURL.path, cloud: cloud,
            shouldContinue: { [weak self] in self?.isRunning ?? false },
            progress: { [weak self] done, total in self?.continuation?.yield(.evicting(done: done, total: total)) })
        for result in results {
            switch result {
            case .evicted(let path, _, _), .vanished(let path): snapshot.entries.removeValue(forKey: path)
            case .held(let path, let hold): holds[path] = hold
            }
        }

        // Also run directory-level brctl evict on non-package folders so any
        // folder-level pin or download intent is cleared in the same action.
        if !cloud.isPackage(folderPath) {
            _ = cloud.evictDirectory(URL(fileURLWithPath: folderPath, isDirectory: true))
            let remaining = snapshot.entries.filter { $0.key.hasPrefix(prefix) }
            if !remaining.isEmpty {
                cloud.settle()
                for (path, entry) in remaining {
                    let after = cloud.localBytes(path)
                    if after < entry.bytes {
                        snapshot.entries.removeValue(forKey: path)
                        holds.removeValue(forKey: path)
                        results.removeAll { $0.path == path }
                        results.append(.evicted(path: path, freed: entry.bytes - after, viaBrctl: true))
                    }
                }
            }
        }

        uploadStateResolved = true
        store.save(snapshot)
        return SweepOutcome(trigger: .manual, results: results, stats: currentStats())
    }

    // MARK: - Stats

    private func currentStats() -> DriveStats {
        DriveStats(entries: snapshot.entries, holds: holds, uploadStateKnown: uploadStateResolved,
                   scannedAt: snapshot.scannedAt, root: rootURL.path)
    }

    private func yieldStats() { continuation?.yield(.stats(currentStats())) }

    private func isWithinRoot(_ path: String) -> Bool {
        path == rootURL.path || path.hasPrefix(rootURL.path + "/")
    }
    private func isExcluded(_ path: String) -> Bool { excludedPaths.contains { path.hasPrefix($0) } }
    private func hasHiddenComponent(_ path: String) -> Bool {
        path.dropFirst(rootURL.path.count).split(separator: "/").contains { $0.hasPrefix(".") }
    }

    private func scheduleSave() {
        guard !pendingSave else { return }
        pendingSave = true
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            pendingSave = false
            store.save(snapshot)
        }
    }

    /// Last known footprint, so the UI opens on a number instead of a spinner.
    static func loadStats(from store: IndexStore = .live) -> DriveStats? {
        guard let snapshot = store.load() else { return nil }
        return DriveStats(entries: snapshot.entries, holds: [:], uploadStateKnown: false,
                          scannedAt: snapshot.scannedAt, root: iCloudDriveRootURL.path)
    }
}
