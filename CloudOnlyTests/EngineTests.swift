import CoreServices
import Foundation
import Testing
@testable import CloudOnly

/// The engine against a temporary directory, a scripted iCloud and an
/// in-memory index. It must never read or write the real index, and it must
/// never call iCloud outside a removal pass.
@Suite("Cloud drive engine")
struct EngineTests {
    private func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: DriveScanner.realPath(NSTemporaryDirectory()), isDirectory: true)
            .appendingPathComponent("cloud-only-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        try Data(count: 4096).write(to: root.appendingPathComponent("Folder/payload.bin"))
        try Data(count: 2048).write(to: root.appendingPathComponent("loose.bin"))
        try Data(count: 100).write(to: root.appendingPathComponent(".hidden.bin"))
        return root
    }

    /// Records what the engine asked of iCloud; answers "accepted, and the
    /// bytes dropped" for everything, and reports a queue that empties once
    /// a directory has been asked.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _evicted: Set<String> = []
        private var _directories: [String] = []
        private var _queueReads = 0
        private let queued: DownloadQueue
        var evicted: Set<String> { lock.withLock { _evicted } }
        var directories: [String] { lock.withLock { _directories } }
        var queueReads: Int { lock.withLock { _queueReads } }

        init(queued: DownloadQueue = .empty) { self.queued = queued }

        var cloud: Cloud {
            Cloud(
                evict: { [self] url in lock.withLock { _ = _evicted.insert(url.path) }; return .accepted },
                evictWithBrctl: { _ in false },
                state: { _ in ItemState() },
                localBytes: { [self] path in lock.withLock { _evicted.contains(path) } ? 0 : (DriveScanner.entry(at: path)?.bytes ?? 0) },
                isPackage: { _ in false },
                settle: {},
                pendingQueue: { [self] in lock.withLock { _queueReads += 1; return _directories.isEmpty ? queued : .empty } },
                evictDirectory: { [self] url in lock.withLock { _directories.append(url.path) }; return true },
                subdirectories: { dir in
                    ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
                        .filter { !$0.hasPrefix(".") }.sorted().map { dir + "/" + $0 }
                        .filter { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &d) && d.boolValue }
                },
                closeFinderWindowsOnDrive: { 0 })
        }
    }

    private final class MemoryStore: @unchecked Sendable {
        private let lock = NSLock()
        private var _saved: [IndexSnapshot] = []
        var saved: [IndexSnapshot] { lock.withLock { _saved } }
        var store: IndexStore {
            IndexStore(load: { nil }, save: { [self] s in lock.withLock { _saved.append(s) } })
        }
    }

    @Test("A census counts visible materialized files by stat and asks iCloud nothing")
    func census() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder()
        let store = MemoryStore()
        let engine = CloudDriveEngine(rootURL: root, cloud: recorder.cloud, store: store.store)

        let outcome = engine.sweepSynchronously(trigger: .automatic)

        #expect(outcome.stats.localFileCount == 2)
        #expect(outcome.stats.localBytes == 8192)
        #expect(outcome.stats.folders == [FolderUsage(name: "Folder", bytes: 4096)])
        #expect(!outcome.stats.uploadStateKnown)
        #expect(recorder.evicted.isEmpty)
        #expect(store.saved.last?.entries.count == 2)
    }

    @Test("A removal pass evicts what iCloud accepts, reports the drop, then clears the queue")
    func removal() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder(queued: DownloadQueue(completedBytes: 0, totalBytes: 500))
        let store = MemoryStore()
        let engine = CloudDriveEngine(rootURL: root, cloud: recorder.cloud, store: store.store)

        let outcome = engine.sweepSynchronously(trigger: .headless)

        #expect(outcome.evictedCount == 2)
        #expect(outcome.freedBytes == 8192)
        #expect(outcome.stats.localFileCount == 0)
        #expect(outcome.stats.uploadStateKnown)
        #expect(recorder.evicted == [root.appendingPathComponent("Folder/payload.bin").path,
                                     root.appendingPathComponent("loose.bin").path])
        #expect(store.saved.last?.entries.isEmpty == true)
        // Nothing here touches the files themselves; that is iCloud's job.
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("loose.bin").path))
        // The queue stage ran after the files: root, then the one folder.
        #expect(outcome.queue?.verdict == .cancelled(bytes: 500))
        #expect(recorder.directories == [root.path, root.appendingPathComponent("Folder").path])
    }

    @Test("Cancelling the queue leaves every local copy in place")
    func cancelOnly() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder(queued: DownloadQueue(completedBytes: 0, totalBytes: 500))
        let engine = CloudDriveEngine(rootURL: root, cloud: recorder.cloud, store: .none)

        let outcome = engine.sweepSynchronously(trigger: .cancelQueue)

        #expect(outcome.evictedCount == 0)
        #expect(outcome.stats.localFileCount == 2)
        #expect(!outcome.stats.uploadStateKnown)
        #expect(recorder.evicted.isEmpty)
        #expect(outcome.queue?.verdict == .cancelled(bytes: 500))
        #expect(outcome.summary == "Cancelled 500 bytes of downloads iCloud had queued.")
    }

    @Test("With the watchdog on, a file that lands is removed again without a request")
    func watchdog() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder(queued: DownloadQueue(completedBytes: 0, totalBytes: 900))
        let engine = CloudDriveEngine(rootURL: root, cloud: recorder.cloud, store: .none, watchdogDelay: 0.5)
        engine.setWatchdog(true)

        let landed = root.appendingPathComponent("landed.bin").path
        var outcomes: [SweepOutcome] = []
        for await event in engine.start() {
            switch event {
            case .sweepFinished(let outcome):
                outcomes.append(outcome)
                if outcome.trigger == .automatic {
                    // The cold census found copies: that already counts as a
                    // landing. Land one more file on top; the debounce may fold
                    // both into one pass or run two, either is correct.
                    try Data(count: 1024).write(to: URL(fileURLWithPath: landed))
                } else if recorder.evicted.contains(landed) {
                    engine.stop()
                }
            case .stopped:
                break
            default:
                continue
            }
            if case .stopped = event { break }
        }
        let watchdogRuns = outcomes.filter { $0.trigger == .watchdog }
        #expect((1...2).contains(watchdogRuns.count))
        #expect(recorder.evicted.contains(landed))
        #expect(recorder.evicted.contains(root.appendingPathComponent("loose.bin").path))
        #expect(watchdogRuns.first?.queue?.verdict == .cancelled(bytes: 900))
        #expect(outcomes.filter { $0.trigger == .manual || $0.trigger == .headless }.isEmpty)
    }

    @Test("With the watchdog on, a queue found by the poll is cancelled without any landing")
    func queuePoll() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("Folder"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("loose.bin"))
        let recorder = Recorder(queued: DownloadQueue(completedBytes: 0, totalBytes: 700))
        let engine = CloudDriveEngine(rootURL: root, cloud: recorder.cloud, store: .none,
                                      watchdogDelay: 0.1, queuePollInterval: 0.3)
        engine.setWatchdog(true)

        var readings: [DownloadQueue?] = []
        var outcome: SweepOutcome?
        for await event in engine.start() {
            switch event {
            case .queue(let reading):
                readings.append(reading)
            case .sweepFinished(let result) where result.trigger == .watchdog:
                outcome = result
                engine.stop()
            case .stopped:
                break
            default:
                continue
            }
            if case .stopped = event { break }
        }
        #expect(outcome?.evictedCount == 0, "nothing was local")
        #expect(outcome?.queue?.verdict == .cancelled(bytes: 700))
        #expect(readings.first??.pendingBytes == 700, "the poll's reading is published before the pass")
        #expect(readings.last??.isEmpty == true, "and the pass publishes the reading after it")
        #expect(recorder.directories == [root.path])
    }

    @Test("With the watchdog off, a landing changes the numbers and nothing else")
    func watchdogOff() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder()
        let engine = CloudDriveEngine(rootURL: root, cloud: recorder.cloud, store: .none, watchdogDelay: 0.2)

        var sawLanding = false
        for await event in engine.start() {
            switch event {
            case .sweepFinished(let outcome) where outcome.trigger == .automatic:
                try Data(count: 1024).write(to: root.appendingPathComponent("landed.bin"))
            case .sweepFinished:
                Issue.record("no removal pass may run without a request")
            case .stats(let stats) where stats.localFileCount == 3:
                sawLanding = true
                try await Task.sleep(for: .seconds(1))
                engine.stop()
            case .stopped:
                break
            default:
                continue
            }
            if case .stopped = event { break }
        }
        #expect(sawLanding)
        #expect(recorder.evicted.isEmpty)
        #expect(recorder.queueReads == 0, "the census never touches iCloud")
    }

    @Test("A missing root is reported as unavailable, not as an empty Drive")
    func missingRoot() async {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cloud-only-missing-\(UUID().uuidString)", isDirectory: true)
        let engine = CloudDriveEngine(rootURL: missing, cloud: Recorder().cloud, store: .none)

        var sawUnavailable = false
        for await event in engine.start() {
            if case .unavailable = event {
                sawUnavailable = true
                engine.stop()
            }
            if case .stopped = event { break }
        }
        #expect(sawUnavailable)
    }

    @Test("Starting cold publishes a census and then watches")
    func coldStart() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = CloudDriveEngine(rootURL: root, cloud: Recorder().cloud, store: .none)

        var stats: DriveStats?
        for await event in engine.start() {
            switch event {
            case .sweepFinished(let outcome):
                stats = outcome.stats
                engine.stop()
            case .stopped:
                break
            default:
                continue
            }
            if case .stopped = event { break }
        }
        #expect(stats?.localFileCount == 2)
    }

    @Test("Cleaning upload cache runs independently of Drive eviction and respects cooldown")
    func cleanCacheTriggerAndCooldown() throws {
        final class CacheState: @unchecked Sendable {
            private let lock = NSLock()
            private var _restarts = 0
            private var _removed: [String] = []
            var restarts: Int { lock.withLock { _restarts } }
            var removed: [String] { lock.withLock { _removed } }
            func recordRestart() { lock.withLock { _restarts += 1 } }
            func recordRemove(_ path: String) { lock.withLock { _removed.append(path) } }
        }

        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = ClonedFilesTarget(
            path: "/tmp/fake/MMCS/ClonedFiles",
            stagedPath: "/tmp/fake/MMCS/ClonedFiles.old",
            activeBytes: 500_000_000,
            stagedBytes: 0
        )
        let state = CacheState()
        var cloud = Recorder().cloud
        cloud.clonedFilesTargets = { [target] }
        cloud.syncStatus = { .idle }
        cloud.stageRename = { _, _ in true }
        cloud.restartBird = { state.recordRestart(); return true }
        cloud.removeDirectory = { path in state.recordRemove(path); return true }
        cloud.realFreeBytes = { 47_000_000_000 }
        cloud.localSnapshots = { [] }

        let gate = ClonedFilesCooldownGate(cooldown: 1800)
        let engine = CloudDriveEngine(rootURL: root, cloud: cloud, store: .none, clonedFilesGate: gate)

        let first = engine.sweepSynchronously(trigger: .cleanCache)
        #expect(first.clonedFiles?.birdRestarted == true)
        #expect(state.restarts == 1)
        #expect(state.removed == [target.stagedPath])

        let second = engine.sweepSynchronously(trigger: .cleanCache)
        if case .cooldownActive = second.clonedFiles?.verdict {} else {
            Issue.record("Expected cooldownActive on immediate retry, got \(String(describing: second.clonedFiles))")
        }
        #expect(state.restarts == 1, "cooldown must block repeated bird restarts")
    }

    @Test("A manual sweep cleans orphaned upload cache after Drive eviction and queue cancel")
    func manualSweepCleansOrphanedCache() throws {
        final class CacheProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var _restarts = 0
            var restarts: Int { lock.withLock { _restarts } }
            func recordRestart() { lock.withLock { _restarts += 1 } }
        }

        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = ClonedFilesTarget(
            path: "/tmp/fake/MMCS/ClonedFiles",
            stagedPath: "/tmp/fake/MMCS/ClonedFiles.old",
            activeBytes: 2_000_000_000,
            stagedBytes: 0
        )
        let probe = CacheProbe()
        var cloud = Recorder().cloud
        cloud.clonedFilesTargets = { [target] }
        cloud.syncStatus = { .idle }
        cloud.stageRename = { _, _ in true }
        cloud.restartBird = { probe.recordRestart(); return true }
        cloud.removeDirectory = { _ in true }
        cloud.realFreeBytes = { 47_000_000_000 }
        cloud.localSnapshots = { [] }

        let engine = CloudDriveEngine(rootURL: root, cloud: cloud, store: .none)
        let outcome = engine.sweepSynchronously(trigger: .headless)
        #expect(outcome.evictedCount == 2)
        #expect(probe.restarts == 1)
        #expect(outcome.summary.contains("Cleaned \(ByteText.string(2_000_000_000))"))
    }

    @Test("With the watchdog on, files held while uploading are automatically evicted once upload finishes")
    func watchdogRetriesHeldUploadsOnPoll() async throws {
        final class UploadGate: @unchecked Sendable {
            private let lock = NSLock()
            private var _uploaded = false
            private var _evicted: Set<String> = []
            var uploaded: Bool {
                get { lock.withLock { _uploaded } }
                set { lock.withLock { _uploaded = newValue } }
            }
            var evicted: Set<String> { lock.withLock { _evicted } }
            func markEvicted(_ path: String) { lock.withLock { _ = _evicted.insert(path) } }
        }

        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("Folder"))

        let gate = UploadGate()
        var cloud = Recorder().cloud
        cloud.state = { _ in ItemState(isUploading: !gate.uploaded, isUploaded: gate.uploaded) }
        cloud.evict = { url in
            guard gate.uploaded else { return .refused }
            gate.markEvicted(url.path)
            return .accepted
        }
        cloud.localBytes = { path in
            gate.evicted.contains(path) ? 0 : (DriveScanner.entry(at: path)?.bytes ?? 0)
        }

        let engine = CloudDriveEngine(
            rootURL: root,
            cloud: cloud,
            store: .none,
            watchdogDelay: 0.05,
            queuePollInterval: 0.15
        )
        engine.setWatchdog(true)

        var watchdogCount = 0
        var finalEvicted = 0
        for await event in engine.start() {
            switch event {
            case .sweepFinished(let outcome) where outcome.trigger == .watchdog:
                watchdogCount += 1
                if watchdogCount == 1 {
                    #expect(outcome.evictedCount == 0)
                    #expect(outcome.stats.holds.first?.reason == .uploading)
                    gate.uploaded = true
                } else {
                    finalEvicted = outcome.evictedCount
                    engine.stop()
                }
            case .stopped:
                break
            default:
                continue
            }
            if case .stopped = event { break }
        }
        #expect(watchdogCount >= 2)
        #expect(finalEvicted == 1)
    }

    @Test("With the watchdog on, orphaned ClonedFiles above threshold is reclaimed on poll even with no local files")
    func watchdogReclaimsClonedFilesOnPoll() async throws {
        final class CacheState: @unchecked Sendable {
            private let lock = NSLock()
            private var _cleaned = false
            private var _restarts = 0
            var cleaned: Bool { lock.withLock { _cleaned } }
            var restarts: Int { lock.withLock { _restarts } }
            func markRestart() { lock.withLock { _restarts += 1 } }
            func markCleaned() { lock.withLock { _cleaned = true } }
        }

        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("Folder"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("loose.bin"))

        let state = CacheState()
        let target = ClonedFilesTarget(
            path: "/tmp/fake/MMCS/ClonedFiles",
            stagedPath: "/tmp/fake/MMCS/ClonedFiles.old",
            activeBytes: 2_000_000_000,
            stagedBytes: 0
        )
        var cloud = Recorder().cloud
        cloud.clonedFilesTargets = { state.cleaned ? [] : [target] }
        cloud.syncStatus = { .idle }
        cloud.stageRename = { _, _ in true }
        cloud.restartBird = { state.markRestart(); return true }
        cloud.removeDirectory = { _ in state.markCleaned(); return true }
        cloud.realFreeBytes = { 47_000_000_000 }

        let engine = CloudDriveEngine(
            rootURL: root,
            cloud: cloud,
            store: .none,
            watchdogDelay: 0.05,
            queuePollInterval: 0.15,
            watchdogCacheCheckInterval: 0.1
        )
        engine.setWatchdog(true)

        var cleanedOutcome: ClonedFilesOutcome?
        for await event in engine.start() {
            switch event {
            case .sweepFinished(let outcome) where outcome.trigger == .watchdog:
                cleanedOutcome = outcome.clonedFiles
                engine.stop()
            case .stopped:
                break
            default:
                continue
            }
            if case .stopped = event { break }
        }
        #expect(state.restarts == 1)
        #expect(state.cleaned)
        if case .cleaned(let removed, _, _, _) = cleanedOutcome?.verdict {
            #expect(removed == 2_000_000_000)
        } else {
            Issue.record("Expected cleaned ClonedFiles outcome, got \(String(describing: cleanedOutcome))")
        }
    }

    @Test("With auto-dedupe enabled, duplicate local videos are moved to Trash before eviction")
    func autoDedupeBeforeEviction() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("Folder"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("loose.bin"))

        let bestPath = root.appendingPathComponent("best.mp4").path
        let worsePath = root.appendingPathComponent("renamed_phone.mp4").path
        try Data(count: 4096).write(to: URL(fileURLWithPath: bestPath))
        try Data(count: 4096).write(to: URL(fileURLWithPath: worsePath))

        let hashes = Array(repeating: UInt64(0x1234_5678_9ABC_DEF0), count: 12)
        let centers = Array(repeating: UInt64(0x0FED_CBA9_8765_4321), count: 12)
        let mask: UInt16 = 0x0FFF

        final class TrashBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _paths: [String] = []
            var paths: [String] { lock.withLock { _paths } }
            func add(_ p: String) { lock.withLock { _paths.append(p) } }
        }
        let trashBox = TrashBox()
        let probe = VideoProbe(
            fileMeta: { path in
                path == bestPath
                    ? VideoFileMeta(bytes: 800_000_000, mtime: 100)
                    : VideoFileMeta(bytes: 1_200_000_000, mtime: 100)
            },
            fingerprint: { path in
                if path == bestPath {
                    return VideoFingerprint(
                        path: path, fileBytes: 800_000_000, mtime: 100, durationSeconds: 300,
                        width: 1920, height: 1080, fps: 60, codec: "hvc1", sharpness: 18,
                        frameHashes: hashes, centerHashes: centers, informativeMask: mask
                    )
                }
                return VideoFingerprint(
                    path: path, fileBytes: 1_200_000_000, mtime: 100, durationSeconds: 300,
                    width: 1280, height: 720, fps: 30, codec: "avc1", sharpness: 12,
                    frameHashes: hashes, centerHashes: centers, informativeMask: mask
                )
            },
            trashItem: { path in
                trashBox.add(path)
                try? FileManager.default.removeItem(atPath: path)
                return true
            },
            pathExists: { path in FileManager.default.fileExists(atPath: path) }
        )

        let recorder = Recorder()
        let engine = CloudDriveEngine(
            rootURL: root,
            cloud: recorder.cloud,
            store: .none,
            videoProbe: probe,
            videoManifestStore: .none,
            dedupeMinAgeSeconds: 0
        )
        engine.setAutoDedupe(true)
        let outcome = engine.sweepSynchronously(trigger: .headless)

        #expect(trashBox.paths == [worsePath])
        #expect(outcome.dedupe?.trashedCount == 1)
        #expect(recorder.evicted == [bestPath], "trashed duplicate is excluded from eviction")
        #expect(outcome.summary.contains("Moved 1 duplicate"))
    }

    @Test("DriveScanner skips node_modules trees, whose thousands of tiny files are not worth an eviction each")
    func scannerSkipsNodeModules() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let nmFile = root.appendingPathComponent("Folder/node_modules/pkg/index.js")
        try FileManager.default.createDirectory(at: nmFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 4096).write(to: nmFile)

        let entries = DriveScanner.scan(root: root.path)
        #expect(entries[nmFile.path] == nil)
        #expect(entries.count == 2)
    }

    @Test("DriveScanner never enters a cloud-only folder, whose readdir would block on iCloud")
    func scannerSkipsCloudOnlyFolders() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Folder").path

        let isCloudOnly = { (path: String) in path == folder }
        #expect(Set(DriveScanner.scan(root: root.path, isCloudOnly: isCloudOnly).keys)
                == [root.appendingPathComponent("loose.bin").path])
        // A subtree rescan starts at the reported folder itself.
        #expect(DriveScanner.scan(root: folder, isCloudOnly: isCloudOnly).isEmpty)

        try Data(count: 4096).write(to: root.appendingPathComponent("Folder/clip.mp4"))
        #expect(VideoDedupe.collectLocalVideos(in: root.path).count == 1)
        #expect(VideoDedupe.collectLocalVideos(in: root.path, isCloudOnly: isCloudOnly).isEmpty)
    }

    @Test("A folder counts as cloud-only by its SF_DATALESS flag")
    func datalessFlag() {
        var info = stat()
        #expect(!DriveScanner.isDataless(info))
        info.st_flags = UInt32(SF_DATALESS)
        #expect(DriveScanner.isDataless(info))
    }

    @Test("With the watchdog on, copies left by the last run are removed without a new landing")
    func warmStartRemovesLeftovers() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder()
        let snapshot = IndexSnapshot(
            volumeUUID: DriveScanner.volumeUUID(for: root.path),
            lastEventID: UInt64(FSEventsGetCurrentEventId()),
            entries: DriveScanner.scan(root: root.path))
        let engine = CloudDriveEngine(
            rootURL: root, cloud: recorder.cloud,
            store: IndexStore(load: { snapshot }, save: { _ in }), watchdogDelay: 0.2)
        engine.setWatchdog(true)
        let timeout = Task { try await Task.sleep(for: .seconds(5)); engine.stop() }

        for await event in engine.start() {
            if case .sweepFinished(let outcome) = event, outcome.trigger == .watchdog { engine.stop() }
        }
        timeout.cancel()
        #expect(recorder.evicted.contains(root.appendingPathComponent("loose.bin").path))
    }

    @Test("With the watchdog on, a copy no event reported is found by the regular census")
    func watchdogFindsUnreportedCopies() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder()
        // The saved index claims the Drive is empty and up to date.
        let snapshot = IndexSnapshot(volumeUUID: DriveScanner.volumeUUID(for: root.path),
                                     lastEventID: UInt64(FSEventsGetCurrentEventId()))
        let engine = CloudDriveEngine(
            rootURL: root, cloud: recorder.cloud,
            store: IndexStore(load: { snapshot }, save: { _ in }),
            watchdogDelay: 0.2, queuePollInterval: 3)
        engine.setWatchdog(true)
        let timeout = Task { try await Task.sleep(for: .seconds(8)); engine.stop() }

        for await event in engine.start() {
            if case .sweepFinished(let outcome) = event, outcome.trigger == .watchdog { engine.stop() }
        }
        timeout.cancel()
        #expect(recorder.evicted.contains(root.appendingPathComponent("loose.bin").path))
    }

    @Test("The app asks the kernel to fail rather than wait for iCloud")
    func neverMaterializes() {
        CloudOnlyMain.failInsteadOfWaitingForICloud()
        #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS)
                == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
    }

    /// A rename is one event for the folder and none for the files in it. iCloud
    /// puts whole packages in place that way, and so does Finder with a dragged folder.
    @Test("With the watchdog on, the files of a folder moved into the Drive are removed too")
    func watchdogSeesMovedFolder() async throws {
        let root = try makeRoot()
        let outside = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let recorder = Recorder()
        let engine = CloudDriveEngine(rootURL: root, cloud: recorder.cloud, store: .none, watchdogDelay: 0.3)
        engine.setWatchdog(true)
        let timeout = Task { try await Task.sleep(for: .seconds(8)); engine.stop() }

        let moved = root.appendingPathComponent("Moved")
        var hasMoved = false
        for await event in engine.start() {
            guard case .sweepFinished(let outcome) = event, outcome.trigger == .watchdog else { continue }
            if hasMoved { engine.stop(); continue }
            try FileManager.default.moveItem(at: outside.appendingPathComponent("Folder"), to: moved)
            hasMoved = true
        }
        timeout.cancel()
        #expect(recorder.evicted.contains(moved.appendingPathComponent("payload.bin").path))
    }

    /// The delay has to outlast the FSEvents latency of 2 s, or every batch of
    /// landings would get its own pass and the debounce would never show.
    @Test("Files that keep landing cannot put the pass off beyond its maximum wait, and the next pass is debounced again")
    func watchdogRunsDuringSteadyLandings() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = CloudDriveEngine(rootURL: root, cloud: Recorder().cloud, store: .none,
                                      watchdogDelay: 3, watchdogMaxWait: 4)
        engine.setWatchdog(true)
        let landings = Task {
            for n in 0..<14 {
                try Data(count: 1024).write(to: root.appendingPathComponent("landed-\(n).bin"))
                try await Task.sleep(for: .seconds(1))
            }
        }
        let timeout = Task { try await Task.sleep(for: .seconds(14)); engine.stop() }

        let clock = ContinuousClock()
        let started = clock.now
        var passes: [ContinuousClock.Instant] = []
        for await event in engine.start() {
            guard case .sweepFinished(let outcome) = event, outcome.trigger == .watchdog else { continue }
            passes.append(clock.now)
            if passes.count == 2 { engine.stop() }
        }
        landings.cancel()
        timeout.cancel()
        try #require(passes.count == 2)
        #expect(passes[0] - started < .seconds(6))
        #expect(passes[1] - passes[0] >= .seconds(2.8))
    }

    @Test("Queue and upload progress refreshes run independently without waiting for an in-flight sweep")
    func queueRefreshDoesNotBlockBehindSweep() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let sweepStarted = DispatchSemaphore(value: 0)
        let releaseSweep = DispatchSemaphore(value: 0)
        var cloud = Recorder().cloud
        cloud.state = { _ in
            sweepStarted.signal()
            releaseSweep.wait()
            return ItemState()
        }
        cloud.syncActivity = {
            SyncActivity(
                download: .empty,
                upload: DownloadQueue(completedBytes: 870, totalBytes: 1_000)
            )
        }

        let engine = CloudDriveEngine(rootURL: root, cloud: cloud, store: .none)
        var observedUpload: DownloadQueue?
        for await event in engine.start() {
            switch event {
            case .sweepFinished(let outcome) where outcome.trigger == .automatic:
                engine.requestSweep(trigger: .manual)
                DispatchQueue.global().async {
                    sweepStarted.wait()
                    engine.requestQueueRefresh()
                }
            case .upload(let upload) where upload?.completedBytes == 870:
                observedUpload = upload
                releaseSweep.signal()
                releaseSweep.signal()
                engine.stop()
            case .stopped:
                break
            default:
                continue
            }
            if case .stopped = event { break }
        }
        #expect(observedUpload == DownloadQueue(completedBytes: 870, totalBytes: 1_000))
    }
}
