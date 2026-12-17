import Foundation
import Testing
@testable import CloudOnly

/// An engine the test drives by hand: it records sweep requests and emits
/// whatever events the test scripts.
final class FakeEngine: CloudDriveMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<DriveEvent>.Continuation?
    private var _sweepRequests: [SweepOutcome.Trigger] = []
    private var _folderEvictRequests: [String] = []
    private var _watchdog: [Bool] = []
    private var _autoDedupe: [Bool] = []
    private var _queueRefreshes = 0
    private(set) var stopped = false

    var sweepRequests: [SweepOutcome.Trigger] { lock.withLock { _sweepRequests } }
    var folderEvictRequests: [String] { lock.withLock { _folderEvictRequests } }
    var watchdogSettings: [Bool] { lock.withLock { _watchdog } }
    var autoDedupeSettings: [Bool] { lock.withLock { _autoDedupe } }
    var queueRefreshes: Int { lock.withLock { _queueRefreshes } }

    func start() -> AsyncStream<DriveEvent> {
        AsyncStream { continuation in
            lock.withLock { self.continuation = continuation }
            continuation.yield(.watching)
        }
    }

    func requestSweep(trigger: SweepOutcome.Trigger) {
        lock.withLock { _sweepRequests.append(trigger) }
    }

    func requestFolderEvict(folderName: String) {
        lock.withLock { _folderEvictRequests.append(folderName) }
    }

    func requestQueueRefresh() {
        lock.withLock { _queueRefreshes += 1 }
    }

    func setWatchdog(_ enabled: Bool) {
        lock.withLock { _watchdog.append(enabled) }
    }

    func setAutoDedupe(_ enabled: Bool) {
        lock.withLock { _autoDedupe.append(enabled) }
    }

    func stop() {
        lock.withLock {
            stopped = true
            continuation?.yield(.stopped)
            continuation?.finish()
            continuation = nil
        }
    }

    func emit(_ event: DriveEvent) {
        _ = lock.withLock { continuation?.yield(event) }
    }
}

/// A throwaway preference domain, so a test never flips the real switch.
private func scratchDefaults(watchdog: Bool? = nil) -> UserDefaults {
    let defaults = UserDefaults(suiteName: "cloud-only-test-\(UUID().uuidString)")!
    if let watchdog { defaults.set(watchdog, forKey: AppModel.watchdogKey) }
    return defaults
}

@MainActor
private func makeModel(
    defaults: UserDefaults = scratchDefaults(),
    storageReader: @escaping @Sendable () -> StorageGauge = { StorageGauge() }
) async -> (AppModel, FakeEngine) {
    let engine = FakeEngine()
    let model = AppModel(engineFactory: { engine }, storageReader: storageReader, initialStats: nil, defaults: defaults)
    model.activate()
    // Let the `.watching` event land.
    while !model.isWatching { await Task.yield() }
    return (model, engine)
}

@MainActor
private func stats(local: Int64, held: [HoldReason: (count: Int, bytes: Int64)] = [:]) -> DriveStats {
    var entries: [String: IndexEntry] = [:]
    var holds: [String: Hold] = [:]
    var remaining = local
    for (reason, share) in held {
        for i in 0..<share.count {
            let path = "/r/\(reason.rawValue)-\(i)"
            let bytes = share.bytes / Int64(share.count)
            entries[path] = IndexEntry(bytes: bytes, mtime: 0)
            holds[path] = Hold(reason: reason)
            remaining -= bytes
        }
    }
    if remaining > 0 { entries["/r/free"] = IndexEntry(bytes: remaining, mtime: 0) }
    return DriveStats(entries: entries, holds: holds, uploadStateKnown: true, scannedAt: nil, root: "/r")
}

@Suite("App model")
@MainActor
struct AppModelTests {
    @Test("The button asks the engine for a manual sweep and shows its outcome")
    func manualSweep() async throws {
        let (model, engine) = await makeModel()
        model.startSweep()
        #expect(model.isBusy)
        #expect(engine.sweepRequests == [.manual])

        let held = stats(local: 700, held: [.notUploaded: (7, 700)])
        engine.emit(.sweepFinished(SweepOutcome(trigger: .manual, results: [], stats: held)))
        await model.waitForCurrentSweep()

        #expect(model.state == .finished)
        let summary = try #require(model.lastRunSummary)
        #expect(summary == "No space was freed. 700 bytes across 7 files can't be removed yet: waiting to upload.")
        #expect(model.blockedExplanation?.contains("hasn't finished uploading") == true)
    }

    @Test("Mixed reasons are each named with their own share")
    func mixedReasons() async throws {
        let (model, engine) = await makeModel()
        model.startSweep()
        let held = stats(local: 500, held: [.notUploaded: (3, 300), .uploading: (2, 200)])
        engine.emit(.sweepFinished(SweepOutcome(
            trigger: .manual,
            results: [.evicted(path: "/r/x", freed: 1000, viaBrctl: false)],
            stats: held)))
        await model.waitForCurrentSweep()

        let summary = try #require(model.lastRunSummary)
        #expect(summary.hasPrefix("Freed 1 KB from 1 file."))
        #expect(summary.contains("300 bytes across 3 files can't be removed yet: waiting to upload."))
        #expect(summary.contains("200 bytes across 2 files can't be removed yet: uploading now."))
    }

    @Test("Repeated clicks cannot start concurrent sweeps")
    func noConcurrentSweeps() async {
        let (model, engine) = await makeModel()
        model.startSweep()
        model.startSweep()
        #expect(engine.sweepRequests == [.manual])
        engine.emit(.sweepFinished(SweepOutcome(trigger: .manual)))
        await model.waitForCurrentSweep()
        model.startSweep()
        #expect(engine.sweepRequests == [.manual, .manual])
    }

    @Test("A census updates the numbers without relabelling the button")
    func censusKeepsState() async {
        let (model, engine) = await makeModel()
        engine.emit(.sweepFinished(SweepOutcome(trigger: .automatic, stats: stats(local: 42))))
        while model.stats == nil { await Task.yield() }
        #expect(model.state == .idle)
        #expect(model.lastRunSummary == nil)
        #expect(model.localBytes == 42)
        #expect(model.menuBarSymbol == "icloud.fill")
    }

    @Test("An unavailable Drive surfaces as such and stops the spinner")
    func unavailable() async {
        let (model, engine) = await makeModel()
        model.startSweep()
        engine.emit(.unavailable("iCloud Drive isn't available."))
        await model.waitForCurrentSweep()
        #expect(model.state == .unavailable(message: "iCloud Drive isn't available."))
        #expect(!model.isBusy)
        #expect(!model.isWatching)
    }

    @Test("Removal progress is exposed while a run is in flight")
    func progress() async {
        let (model, engine) = await makeModel()
        model.startSweep()
        engine.emit(.evicting(done: 3, total: 9))
        while model.evictProgress == nil { await Task.yield() }
        #expect(model.evictProgress?.done == 3)
        #expect(model.evictProgress?.total == 9)
        engine.emit(.sweepFinished(SweepOutcome(trigger: .manual)))
        await model.waitForCurrentSweep()
        #expect(model.evictProgress == nil)
    }

    @Test("Refresh replaces the engine and stops the old one")
    func refresh() async {
        let (model, engine) = await makeModel()
        model.refresh()
        #expect(engine.stopped)
    }

    @Test("The menu bar symbol follows the local footprint")
    func symbol() {
        let empty = AppModel(engineFactory: { FakeEngine() }, initialStats: DriveStats(), defaults: scratchDefaults())
        #expect(empty.menuBarSymbol == "icloud")
        let full = AppModel(engineFactory: { FakeEngine() }, initialStats: stats(local: 1), defaults: scratchDefaults())
        #expect(full.menuBarSymbol == "icloud.fill")
    }

    @Test("The cancel button asks for the queue alone and labels the run as such")
    func cancelQueue() async throws {
        let (model, engine) = await makeModel()
        model.cancelQueue()
        #expect(model.isBusy)
        #expect(model.activeTrigger == .cancelQueue)
        #expect(engine.sweepRequests == [.cancelQueue])

        let queue = QueueOutcome(verdict: .cancelled(bytes: 2_000), directoriesAsked: 3, finderWindowsClosed: 1, after: .empty)
        engine.emit(.queue(.empty))
        engine.emit(.sweepFinished(SweepOutcome(trigger: .cancelQueue, results: [], stats: stats(local: 42), queue: queue)))
        await model.waitForCurrentSweep()

        #expect(model.state == .finished)
        #expect(model.activeTrigger == nil)
        #expect(model.localBytes == 42, "local copies are untouched by a cancel")
        #expect(model.lastRunSummary == "Cancelled 2 KB of downloads iCloud had queued. Closed 1 Finder window on iCloud Drive.")
        #expect(model.queue == .known(.empty))
        #expect(model.queuedBytes == nil)
    }

    @Test("A queue reading is exposed as bytes still to come, or as unreadable")
    func queueReading() async {
        let (model, engine) = await makeModel()
        #expect(engine.queueRefreshes == 1, "asked once at start-up")
        engine.emit(.queue(DownloadQueue(completedBytes: 100, totalBytes: 600)))
        while model.queue == .unread { await Task.yield() }
        #expect(model.queuedBytes == 500)
        engine.emit(.queue(nil))
        while model.queue != .unreadable { await Task.yield() }
        #expect(model.queuedBytes == nil)
        model.refreshQueue()
        #expect(engine.queueRefreshes == 2)
    }

    @Test("A watchdog outcome is shown without relabelling the button and clears evictProgress")
    func watchdogOutcome() async {
        let (model, engine) = await makeModel()
        engine.emit(.evicting(done: 7, total: 7))
        while model.evictProgress == nil { await Task.yield() }
        engine.emit(.sweepFinished(SweepOutcome(
            trigger: .watchdog,
            results: [.evicted(path: "/r/x", freed: 3_000, viaBrctl: false)],
            stats: stats(local: 0),
            queue: QueueOutcome(verdict: .empty))))
        while model.lastOutcome == nil { await Task.yield() }
        #expect(model.state == .idle)
        #expect(!model.isBusy)
        #expect(model.evictProgress == nil)
        #expect(model.lastRunSummary == "Freed 3 KB from 1 file. iCloud has nothing queued for download.")
        #expect(model.compactFeedback == "Freed 3 KB automatically.")
    }

    @Test("Watchdog no-op while files upload suppresses noisy prose and surfaces live upload progress")
    func watchdogNoOpAndLiveUpload() async {
        let (model, engine) = await makeModel()
        engine.emit(.upload(DownloadQueue(completedBytes: 500, totalBytes: 1000)))
        engine.emit(.sweepFinished(SweepOutcome(
            trigger: .watchdog,
            results: [],
            stats: stats(local: 1000, held: [.uploading: (2, 1000)]),
            queue: QueueOutcome(verdict: .empty))))
        while model.lastOutcome == nil { await Task.yield() }
        #expect(model.uploadProgress == DownloadQueue(completedBytes: 500, totalBytes: 1000))
        #expect(model.isUploadingNow)
        #expect(!model.hasRemovableFiles)
        #expect(model.compactFeedback == nil)
        #expect(model.menuBarBadge == MenuBarBadge(symbol: "icloud.and.arrow.up.fill", tone: .uploading))
    }

    @Test("Menu bar badge color and symbol track clear, uploading, downloading, space-to-free, and error states")
    func menuBarBadgeStates() async {
        let (model, engine) = await makeModel()
        engine.emit(.sweepFinished(SweepOutcome(trigger: .automatic, stats: DriveStats())))
        while model.stats == nil { await Task.yield() }
        #expect(model.menuBarBadge == MenuBarBadge(symbol: "checkmark.icloud.fill", tone: .clear))

        engine.emit(.sweepFinished(SweepOutcome(trigger: .manual, stats: stats(local: 500))))
        while model.stats?.localBytes != 500 { await Task.yield() }
        #expect(model.menuBarBadge == MenuBarBadge(symbol: "icloud.fill", tone: .attention))

        engine.emit(.queue(DownloadQueue(completedBytes: 0, totalBytes: 900)))
        while model.queuedBytes != 900 { await Task.yield() }
        #expect(model.menuBarBadge == MenuBarBadge(symbol: "icloud.and.arrow.down.fill", tone: .attention))

        engine.emit(.unavailable("Offline"))
        while model.state != .unavailable(message: "Offline") { await Task.yield() }
        #expect(model.menuBarBadge == MenuBarBadge(symbol: "xmark.icloud.fill", tone: .error))
    }

    @Test("The watchdog switch is read from defaults, handed to the engine, and persisted")
    func watchdogSwitch() async {
        let defaults = scratchDefaults(watchdog: true)
        let (model, engine) = await makeModel(defaults: defaults)
        #expect(model.watchdogEnabled)
        #expect(engine.watchdogSettings == [true], "handed over before the engine starts")

        model.watchdogEnabled = false
        #expect(engine.watchdogSettings == [true, false])
        #expect(defaults.bool(forKey: AppModel.watchdogKey) == false)

        let (fresh, _) = await makeModel(defaults: scratchDefaults())
        #expect(!fresh.watchdogEnabled, "off unless the user turned it on")
    }

    @Test("Activating populates storage immediately and exposes cleanable upload cache")
    func storageOnActivateAndCleanCache() async throws {
        let gauge = StorageGauge(
            diskTotal: 245_000_000_000,
            diskFree: 15_000_000_000,
            diskPurgeable: 39_000_000_000,
            clonedFilesBytes: 34_000_000_000,
            localSnapshots: ["com.apple.TimeMachine.2026-12-10-180000.local"],
            iCloudAvailable: 1_000_000_000_000
        )
        let (model, engine) = await makeModel(storageReader: { gauge })
        while model.storage == nil { await Task.yield() }

        #expect(model.storage == gauge)
        #expect(model.cleanableClonedFilesBytes == 34_000_000_000)

        model.cleanClonedFiles()
        #expect(model.isBusy)
        #expect(model.activeTrigger == .cleanCache)
        #expect(engine.sweepRequests == [.cleanCache])

        let cacheOutcome = ClonedFilesOutcome(
            verdict: .cleaned(
                removedBytes: 34_000_000_000,
                realFreeBefore: 15_000_000_000,
                realFreeAfter: 47_000_000_000,
                localSnapshots: []
            ),
            birdRestarted: true
        )
        engine.emit(.sweepFinished(SweepOutcome(trigger: .cleanCache, stats: stats(local: 42), clonedFiles: cacheOutcome)))
        await model.waitForCurrentSweep()

        #expect(model.state == .finished)
        #expect(model.activeTrigger == nil)
        #expect(model.lastRunSummary?.contains("Cleaned \(ByteText.string(34_000_000_000))") == true)
    }

    @Test("Concurrent refreshStorage calls coalesce into a single in-flight read")
    func storageRefreshSingleFlight() async {
        final class ReaderCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _calls = 0
            let gate = DispatchSemaphore(value: 0)
            var calls: Int { lock.withLock { _calls } }
            func read() -> StorageGauge {
                lock.withLock { _calls += 1 }
                gate.wait()
                return StorageGauge(diskTotal: 100, diskFree: 50)
            }
        }
        let counter = ReaderCounter()
        let (model, _) = await makeModel(storageReader: { counter.read() })
        while counter.calls == 0 { await Task.yield() }
        // While activate()'s read is still in flight, additional refreshes coalesce.
        model.refreshStorage()
        model.refreshStorage()
        counter.gate.signal()
        while model.storage == nil { await Task.yield() }
        #expect(counter.calls == 1)
    }

    @Test("Auto-dedupe defaults to on, hands its setting to the engine, and persists changes")
    func autoDedupeSwitch() async {
        let defaults = scratchDefaults()
        let (model, engine) = await makeModel(defaults: defaults)
        #expect(model.autoDedupeEnabled)
        #expect(engine.autoDedupeSettings == [true])

        model.autoDedupeEnabled = false
        #expect(engine.autoDedupeSettings == [true, false])
        #expect(defaults.bool(forKey: AppModel.autoDedupeKey) == false)
    }

    @Test("Folder dedupe scans local videos, moves lower-quality duplicates to Trash, and publishes outcome")
    func folderDedupe() async throws {
        let dir = URL(fileURLWithPath: DriveScanner.realPath(NSTemporaryDirectory()), isDirectory: true)
            .appendingPathComponent("cloud-only-dedupe-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hiPath = dir.appendingPathComponent("clip_1080p.mp4").path
        let loPath = dir.appendingPathComponent("clip_720p_bloated.mp4").path
        try Data(count: 4096).write(to: URL(fileURLWithPath: hiPath))
        try Data(count: 8192).write(to: URL(fileURLWithPath: loPath))

        let hashes = Array(repeating: UInt64(0xAA55_AA55_AA55_AA55), count: 12)
        let centers = Array(repeating: UInt64(0x33CC_33CC_33CC_33CC), count: 12)
        let mask: UInt16 = 0x0FFF

        final class TrashRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _trashed: [String] = []
            var trashed: [String] { lock.withLock { _trashed } }
            func record(_ path: String) { lock.withLock { _trashed.append(path) } }
        }
        let recorder = TrashRecorder()
        let probe = VideoProbe(
            fileMeta: { path in
                path == hiPath
                    ? VideoFileMeta(bytes: 500_000_000, mtime: 100)
                    : VideoFileMeta(bytes: 1_500_000_000, mtime: 100)
            },
            fingerprint: { path in
                if path == hiPath {
                    return VideoFingerprint(
                        path: path, fileBytes: 500_000_000, mtime: 100, durationSeconds: 120,
                        width: 1920, height: 1080, fps: 30, codec: "avc1", sharpness: 15,
                        frameHashes: hashes, centerHashes: centers, informativeMask: mask
                    )
                }
                return VideoFingerprint(
                    path: path, fileBytes: 1_500_000_000, mtime: 100, durationSeconds: 120,
                    width: 1280, height: 720, fps: 30, codec: "avc1", sharpness: 12,
                    frameHashes: hashes, centerHashes: centers, informativeMask: mask
                )
            },
            trashItem: { path in recorder.record(path); return true },
            pathExists: { _ in true }
        )

        let engine = FakeEngine()
        let model = AppModel(
            engineFactory: { engine },
            storageReader: { StorageGauge() },
            videoProbe: probe,
            videoManifestStore: .none,
            initialStats: nil,
            defaults: scratchDefaults()
        )
        model.activate()
        while !model.isWatching { await Task.yield() }

        model.dedupeFolder(dir)
        await model.waitForDedupe()

        #expect(!model.isDeduping)
        #expect(recorder.trashed == [loPath])
        #expect(model.lastDedupeOutcome?.trashedCount == 1)
        #expect(model.lastDedupeOutcome?.freedBytes == 1_500_000_000)
    }
}
