import Foundation
import Testing
@testable import CloudOnly

/// Scripted cache/sync environment behind `Cloud` so tests never touch live
/// iCloud Drive, `bird`, or `~/Library/Caches/CloudKit`.
private final class CacheHarness: @unchecked Sendable {
    private let lock = NSLock()
    var targets: [ClonedFilesTarget]
    var statuses: [SyncStatus?]
    var freeReadings: [Int64]
    var snapshots: [String]
    var renameSucceeds = true
    var removeSucceeds = true
    var restartSucceeds = true

    private(set) var events: [String] = []
    private(set) var statusCalls = 0
    private(set) var renameCalls: [(String, String)] = []
    private(set) var removeCalls: [String] = []
    private(set) var restartCalls = 0
    private(set) var settleCalls = 0
    private(set) var snapshotCalls = 0

    init(
        targets: [ClonedFilesTarget],
        statuses: [SyncStatus?] = [.idle],
        freeReadings: [Int64] = [15_000_000_000, 47_000_000_000],
        snapshots: [String] = []
    ) {
        self.targets = targets
        self.statuses = statuses
        self.freeReadings = freeReadings
        self.snapshots = snapshots
    }

    var cloud: Cloud {
        Cloud(
            evict: { _ in .accepted },
            evictWithBrctl: { _ in false },
            state: { _ in ItemState() },
            localBytes: { _ in 0 },
            isPackage: { _ in false },
            settle: {},
            pendingQueue: { .empty },
            evictDirectory: { _ in true },
            subdirectories: { _ in [] },
            closeFinderWindowsOnDrive: { 0 },
            syncStatus: { [self] in
                lock.withLock {
                    statusCalls += 1
                    events.append("status")
                    guard !statuses.isEmpty else { return nil }
                    let next = statuses.first!
                    if statuses.count > 1 { statuses.removeFirst() }
                    return next
                }
            },
            clonedFilesTargets: { [self] in
                lock.withLock {
                    events.append("probe")
                    return targets
                }
            },
            stageRename: { [self] from, to in
                lock.withLock {
                    renameCalls.append((from, to))
                    events.append("rename")
                    return renameSucceeds
                }
            },
            removeDirectory: { [self] path in
                lock.withLock {
                    removeCalls.append(path)
                    events.append("remove:\((path as NSString).lastPathComponent)")
                    return removeSucceeds
                }
            },
            restartBird: { [self] in
                lock.withLock {
                    restartCalls += 1
                    events.append("restart-bird")
                    return restartSucceeds
                }
            },
            realFreeBytes: { [self] in
                lock.withLock {
                    events.append("real-free")
                    guard !freeReadings.isEmpty else { return 0 }
                    let next = freeReadings.first!
                    if freeReadings.count > 1 { freeReadings.removeFirst() }
                    return next
                }
            },
            localSnapshots: { [self] in
                lock.withLock {
                    snapshotCalls += 1
                    events.append("snapshots")
                    return snapshots
                }
            },
            settleRestart: { [self] in
                lock.withLock {
                    settleCalls += 1
                    events.append("settle")
                }
            }
        )
    }
}

@Suite("macOS 27 brctl status parsing")
struct SyncStatusTests {
    @Test("ANSI codes, uninstalled-app containers, oob-sync-ack, has-synced-down and footer parse as idle")
    func idleMacOS27() throws {
        let raw = """
        60 containers matching '*'
        <5{8}3.n{1}t.w{6}p.W{6}p[47] \u{1B}[0;1;30mbackground\u{1B}[0m {client:\u{1B}[0;1mblocked-app-uninstalled\u{1B}[0m server:full-sync|ever-full-sync sync:idle last-sync:2026-12-10 20:03:57.003, consistent zoneActiveState:{(null)} appuninstalled:2026-12-10 19:03:59 +0000}>
        \u{1B}[0;1;34m>>> SYNC DISABLED (app not installed)\u{1B}[0m
        <c{1}m.a{3}e.C{7}s[1] \u{1B}[0;1;32mforeground\u{1B}[0m {client:idle server:full-sync|fetched-recents sync:oob-sync-ack last-sync:2026-12-11 01:00:10.038, requestID:4576, caught-up, appuninstalled:(null)}>
        <c{1}m.a{3}e.A{7}r[3] \u{1B}[0;1;30mbackground\u{1B}[0m {client:idle server:full-sync|fetched-recents|fetched-favorites|ever-full-sync sync:has-synced-down last-sync:2026-12-11 06:22:07.929, consistent zoneActiveState:{rid:1} appuninstalled:(null)}>
        <i{4}d.c{1}m.a{3}e.s{7}s.r{5}e[48] \u{1B}[0;1;30mbackground\u{1B}[0m {client:\u{1B}[0;1mneeds-sync|blocked-app-uninstalled\u{1B}[0m server:full-sync sync:idle last-sync:2026-12-10 20:03:59.772, consistent appuninstalled:2026-12-10 19:03:59 +0000}>
        \u{1B}[0;1;34m>>> SYNC DISABLED (app not installed)\u{1B}[0m
        <i{4}d.c{1}m.q{5}r.Q{5}r.S{4}d[28] background {client:blocked-app-uninstalled|wants-data-unlinked server:full-sync sync:has-synced-down last-sync:2026-12-11 06:22:19.395, caught-up appuninstalled:2026-12-11 05:22:28 +0000}>

        Desktop & Documents: current=NO lastEnabled=(never) lastDisabled=(never)
        """
        let status = try #require(SyncStatus.parse(raw))
        #expect(status.totalContainers == 5)
        #expect(status.disabledContainers == 3)
        #expect(status.activeContainers.isEmpty)
        #expect(status.activeItemLines == 0)
        #expect(status.isIdle)
    }

    @Test("Active upload, download or enabled needs-sync blocks cleanup")
    func activeTransfersBlock() throws {
        let uploading = """
        2 containers matching '*'
        <c{1}m.a{3}e.C{7}s[1] \u{1B}[0;1;32mforeground\u{1B}[0m {client:\u{1B}[0;1;31mneeds-upload\u{1B}[0m server:full-sync sync:sync-up}>
        <c{1}m.a{3}e.N{5}s[2] background {client:idle sync:oob-sync-ack}>
        """
        let s1 = try #require(SyncStatus.parse(uploading))
        #expect(!s1.isIdle)
        #expect(s1.activeContainers == [.init(name: "c{1}m.a{3}e.C{7}s[1]", clientState: "needs-upload", syncState: "sync-up")])

        let needsSyncEnabled = """
        1 container matching '*'
        <c{1}m.a{3}e.C{7}s[1] foreground {client:needs-sync sync:idle}>
        """
        let s2 = try #require(SyncStatus.parse(needsSyncEnabled))
        #expect(!s2.isIdle)
        #expect(s2.activeContainers.count == 1)

        let uninstalledButSyncing = """
        1 container matching '*'
        <i{4}d.app[9] background {client:needs-sync|blocked-app-uninstalled sync:sync-up}>
        """
        let s3 = try #require(SyncStatus.parse(uninstalledButSyncing))
        #expect(!s3.isIdle)
        #expect(s3.activeContainers.count == 1)

        let downloadingSync = """
        1 container matching '*'
        <c{1}m.a{3}e.C{7}s[1] foreground {client:idle sync:sync-down}>
        """
        let s4 = try #require(SyncStatus.parse(downloadingSync))
        #expect(!s4.isIdle)

        let mixedSyncUpAndSyncedDown = """
        1 container matching '*'
        <c{1}m.a{3}e.C{7}s[1] foreground {client:idle sync:needs-sync-up|has-synced-down}>
        """
        let s5 = try #require(SyncStatus.parse(mixedSyncUpAndSyncedDown))
        #expect(!s5.isIdle)
    }

    @Test("Unclean item lines under an otherwise idle container block cleanup")
    func uncleanItemLineBlocks() throws {
        let raw = """
        1 container matching '*'
        <c{1}m.a{3}e.C{7}s[1] foreground {client:idle sync:idle}>
          > f:documentContent__123 needs-upload
        """
        let status = try #require(SyncStatus.parse(raw))
        #expect(status.activeItemLines == 1)
        #expect(!status.isIdle)
    }

    @Test("Empty or unrecognized output fails closed as nil")
    func failsClosed() {
        #expect(SyncStatus.parse("") == nil)
        #expect(SyncStatus.parse("brctl: daemon unavailable\n") == nil)
    }

    @Test("Multi-provider fileproviderctl dump scopes download progress to iCloud Drive")
    func multiProviderDumpParser() {
        let lines = [
            "2 providers",
            "=====================================================",
            "com.example.OtherProvider",
            "=====================================================",
            "    + download progress: <gprogress:NSProgressFileOperationKindDownloading Completed: 10 of 999999>",
            "=====================================================",
            "com.apple.CloudDocs.iCloudDriveFileProvider",
            "=====================================================",
            "    + download progress: <gprogress:NSProgressFileOperationKindDownloading url:~/L{5}y/M{14}s>",
        ]
        var parser = DownloadQueue.DumpParser()
        var found: DownloadQueue?
        for line in lines {
            if let q = parser.feed(Substring(line)) {
                found = q
                break
            }
        }
        #expect(found == .empty)
    }

    @Test("DumpParser captures upload progress alongside download progress")
    func dumpParserCapturesUploadAndDownload() {
        let lines = [
            "=====================================================",
            "com.apple.CloudDocs.iCloudDriveFileProvider",
            "=====================================================",
            "    + upload progress: <gprogress:NSProgressFileOperationKindUploading Completed: 300 of 1000 url:~/L{5}y/M{14}s>",
            "    + download progress: <gprogress:NSProgressFileOperationKindDownloading url:~/L{5}y/M{14}s>",
        ]
        var parser = DownloadQueue.DumpParser()
        var download: DownloadQueue?
        for line in lines {
            if let q = parser.feed(Substring(line)) {
                download = q
                break
            }
        }
        #expect(download == .empty)
        #expect(parser.upload == DownloadQueue(completedBytes: 300, totalBytes: 1000))
        #expect(parser.upload?.fractionCompleted == 0.3)
    }
}

@Suite("ClonedFiles cleanup safety")
struct ClonedFilesCleanupTests {
    static let bigTarget = ClonedFilesTarget(
        path: "/tmp/bird/hash1/MMCS/ClonedFiles",
        stagedPath: "/tmp/bird/hash1/MMCS/ClonedFiles.old",
        activeBytes: 34_000_000_000,
        stagedBytes: 0
    )

    @Test("Absent or small ClonedFiles is a strict no-op: zero brctl calls and zero bird restarts")
    func noOpBelowThreshold() {
        let emptyHarness = CacheHarness(targets: [])
        let gate = ClonedFilesCooldownGate(cooldown: 1800)
        let r1 = ClonedFilesCleanup.run(cloud: emptyHarness.cloud, gate: gate)
        #expect(r1.verdict == .nothingToClean)
        #expect(!r1.birdRestarted)
        #expect(r1.detailForSweepSummary == nil)
        #expect(emptyHarness.statusCalls == 0)
        #expect(emptyHarness.restartCalls == 0)

        let smallTarget = ClonedFilesTarget(
            path: "/tmp/bird/hash1/MMCS/ClonedFiles",
            stagedPath: "/tmp/bird/hash1/MMCS/ClonedFiles.old",
            activeBytes: 50_000_000,
            stagedBytes: 0
        )
        let smallHarness = CacheHarness(targets: [smallTarget])
        let r2 = ClonedFilesCleanup.run(cloud: smallHarness.cloud, gate: gate)
        #expect(r2.verdict == .belowThreshold(bytes: 50_000_000, threshold: ClonedFilesCleanup.defaultMinimumBytes))
        #expect(r2.detailForSweepSummary == nil)
        #expect(smallHarness.statusCalls == 0)
        #expect(smallHarness.restartCalls == 0)
    }

    @Test("Active sync or unreadable brctl status aborts before touching anything")
    func abortsWhenSyncActiveOrUnavailable() {
        let activeStatus = SyncStatus(
            totalContainers: 2,
            disabledContainers: 0,
            activeContainers: [.init(name: "CloudDocs", clientState: "needs-upload", syncState: "sync-up")]
        )
        let activeHarness = CacheHarness(targets: [Self.bigTarget], statuses: [activeStatus])
        let gate = ClonedFilesCooldownGate(cooldown: 1800)
        let r1 = ClonedFilesCleanup.run(cloud: activeHarness.cloud, gate: gate)
        #expect(r1.verdict == .skippedSyncActive(bytes: 34_000_000_000, activeContainers: 1, activeItems: 0))
        #expect(activeHarness.renameCalls.isEmpty)
        #expect(activeHarness.restartCalls == 0)
        #expect(activeHarness.removeCalls.isEmpty)

        let unavailableHarness = CacheHarness(targets: [Self.bigTarget], statuses: [nil])
        let r2 = ClonedFilesCleanup.run(cloud: unavailableHarness.cloud, gate: gate)
        #expect(r2.verdict == .syncStatusUnavailable(bytes: 34_000_000_000))
        #expect(unavailableHarness.renameCalls.isEmpty)
        #expect(unavailableHarness.restartCalls == 0)
    }

    @Test("Idle verification runs stage-rename, one bird restart, idle wait, delete, then real-free and snapshot check")
    func fullSafeSequence() {
        // First status is idle (pre-check); after restart, first poll is nil (bird restarting), second is idle.
        let harness = CacheHarness(
            targets: [Self.bigTarget],
            statuses: [.idle, nil, .idle],
            freeReadings: [15_000_000_000, 47_000_000_000],
            snapshots: []
        )
        let gate = ClonedFilesCooldownGate(cooldown: 1800)
        let outcome = ClonedFilesCleanup.run(cloud: harness.cloud, gate: gate)

        #expect(outcome.birdRestarted)
        #expect(outcome.verdict == .cleaned(
            removedBytes: 34_000_000_000,
            realFreeBefore: 15_000_000_000,
            realFreeAfter: 47_000_000_000,
            localSnapshots: []
        ))
        #expect(harness.events == [
            "probe", "status", "real-free",
            "rename", "restart-bird",
            "settle", "status", "settle", "status",
            "remove:ClonedFiles.old", "real-free", "snapshots",
        ])
        #expect(harness.restartCalls == 1)
        #expect(harness.renameCalls.count == 1)
        #expect(harness.removeCalls == [Self.bigTarget.stagedPath])
        #expect(outcome.summary.contains("Cleaned \(ByteText.string(34_000_000_000))"))
        #expect(outcome.summary.contains("real free space rose by \(ByteText.string(32_000_000_000))"))
    }

    @Test("APFS snapshots are surfaced when freed blocks may be pinned")
    func surfacesLocalSnapshots() {
        let harness = CacheHarness(
            targets: [Self.bigTarget],
            statuses: [.idle, .idle],
            freeReadings: [15_000_000_000, 15_000_000_000],
            snapshots: ["com.apple.TimeMachine.2026-12-10-180000.local", "com.apple.os.update-123"]
        )
        let outcome = ClonedFilesCleanup.run(cloud: harness.cloud, gate: ClonedFilesCooldownGate(cooldown: 1800))
        #expect(outcome.summary.contains("2 local APFS snapshots may pin freed blocks"))
    }

    @Test("Leftover ClonedFiles.old is removed when idle without restarting bird")
    func cleansLeftoverStagedWithoutRestart() {
        let leftover = ClonedFilesTarget(
            path: "/tmp/bird/hash1/MMCS/ClonedFiles",
            stagedPath: "/tmp/bird/hash1/MMCS/ClonedFiles.old",
            activeBytes: 0,
            stagedBytes: 500_000_000
        )
        let harness = CacheHarness(targets: [leftover], statuses: [.idle], freeReadings: [20_000_000_000, 20_500_000_000])
        let outcome = ClonedFilesCleanup.run(cloud: harness.cloud, gate: ClonedFilesCooldownGate(cooldown: 1800))

        #expect(!outcome.birdRestarted)
        #expect(harness.restartCalls == 0)
        #expect(harness.renameCalls.isEmpty)
        #expect(harness.removeCalls == [leftover.stagedPath])
        #expect(outcome.verdict == .cleaned(
            removedBytes: 500_000_000,
            realFreeBefore: 20_000_000_000,
            realFreeAfter: 20_500_000_000,
            localSnapshots: []
        ))
    }

    @Test("If bird never returns idle after restart, aborts without deleting staged files or retrying")
    func abortsWithoutRetryLoop() {
        let busy = SyncStatus(
            totalContainers: 1,
            activeContainers: [.init(name: "CloudDocs", clientState: "needs-sync", syncState: "sync-up")]
        )
        let harness = CacheHarness(targets: [Self.bigTarget], statuses: [.idle, busy])
        let gate = ClonedFilesCooldownGate(cooldown: 1800)
        let outcome = ClonedFilesCleanup.run(cloud: harness.cloud, gate: gate, maxIdleChecks: 3)

        #expect(outcome.birdRestarted)
        #expect(outcome.verdict == .abortedNotIdleAfterRestart(stagedBytes: 34_000_000_000))
        #expect(harness.restartCalls == 1, "must never retry bird restart in a loop")
        #expect(harness.settleCalls == 3)
        #expect(harness.removeCalls.isEmpty, "staged files stay intact if idle is not confirmed")
    }

    @Test("Cooldown gate prevents retry loops until cooldown elapses, and single-flight rejects re-entry")
    func cooldownAndSingleFlight() {
        final class FakeClock: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Date(timeIntervalSince1970: 1_800_000_000)
            func now() -> Date { lock.withLock { value } }
            func advance(by seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
        }
        let clock = FakeClock()
        let gate = ClonedFilesCooldownGate(cooldown: 1800, now: { clock.now() })

        let first = CacheHarness(targets: [Self.bigTarget], statuses: [.idle, .idle])
        let r1 = ClonedFilesCleanup.run(cloud: first.cloud, gate: gate)
        #expect(r1.birdRestarted)

        // Immediate retry is rejected before touching any Cloud closure.
        let second = CacheHarness(targets: [Self.bigTarget], statuses: [.idle, .idle])
        let r2 = ClonedFilesCleanup.run(cloud: second.cloud, gate: gate)
        #expect(r2.verdict == .cooldownActive(remainingSeconds: 1800))
        #expect(second.events.isEmpty)

        // Advance clock past cooldown -> allowed again.
        clock.advance(by: 1801)
        let third = CacheHarness(targets: [Self.bigTarget], statuses: [.idle, .idle])
        let r3 = ClonedFilesCleanup.run(cloud: third.cloud, gate: gate)
        #expect(r3.birdRestarted)

        // Single-flight lock rejects concurrent entry cleanly.
        let busyGate = ClonedFilesCooldownGate(cooldown: 0)
        #expect(busyGate.begin() == .acquired)
        let concurrent = CacheHarness(targets: [Self.bigTarget], statuses: [.idle])
        let r4 = ClonedFilesCleanup.run(cloud: concurrent.cloud, gate: busyGate)
        #expect(r4.verdict == .inFlight)
        #expect(concurrent.events.isEmpty)
        busyGate.end()
    }

    @Test("Rename failure aborts before restarting bird or deleting anything")
    func renameFailureStopsEarly() {
        let harness = CacheHarness(targets: [Self.bigTarget], statuses: [.idle])
        harness.renameSucceeds = false
        let outcome = ClonedFilesCleanup.run(cloud: harness.cloud, gate: ClonedFilesCooldownGate(cooldown: 1800))
        #expect(outcome.verdict == .failed(stage: "rename", bytes: 34_000_000_000))
        #expect(harness.restartCalls == 0)
        #expect(harness.removeCalls.isEmpty)
    }

    @Test("ClonedFilesScanner measures only direct MMCS/ClonedFiles directories via lstat and ignores symlinks")
    func scannerUsesLstatOnly() throws {
        let root = URL(fileURLWithPath: DriveScanner.realPath(NSTemporaryDirectory()), isDirectory: true)
            .appendingPathComponent("cloud-only-bird-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let active = root.appendingPathComponent("acct1/MMCS/ClonedFiles", isDirectory: true)
        let staged = root.appendingPathComponent("acct1/MMCS/ClonedFiles.old", isDirectory: true)
        let assets = root.appendingPathComponent("acct1/Assets", isDirectory: true)
        let packages = root.appendingPathComponent("Packages/MMCS/ClonedFiles", isDirectory: true)
        let outside = root.appendingPathComponent("outside.bin")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: packages, withIntermediateDirectories: true)
        try Data(count: 8192).write(to: active.appendingPathComponent("documentContent__1_fileContent"))
        try Data(count: 4096).write(to: staged.appendingPathComponent("stale.mp4"))
        try Data(count: 16384).write(to: assets.appendingPathComponent("ignored.bin"))
        try Data(count: 16384).write(to: packages.appendingPathComponent("ignored.bin"))
        try Data(count: 32768).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: active.appendingPathComponent("link"),
            withDestinationURL: outside
        )

        let scanned = ClonedFilesScanner.scan(birdCacheRoot: root.path)
        #expect(scanned.count == 1)
        let target = try #require(scanned.first)
        #expect(target.path == active.path)
        #expect(target.stagedPath == staged.path)
        #expect(target.activeBytes == 8192, "symlink target outside ClonedFiles must not be counted")
        #expect(target.stagedBytes == 4096)
    }
}

@Suite("Storage gauge and subprocess bounds")
struct StorageGaugeAndToolTests {
    @Test("Real free space drives usedFraction; purgeable is derived and clamped safely")
    func realFreeVsPurgeable() {
        let normal = StorageGauge.volume(
            totalBytes: 245_000_000_000,
            freeBytes: 15_000_000_000,
            importantUsageBytes: 54_000_000_000
        )
        #expect(normal.diskFree == 15_000_000_000)
        #expect(normal.diskPurgeable == 39_000_000_000)
        #expect(normal.diskAvailable == 54_000_000_000)
        #expect(normal.diskUsed == 230_000_000_000)
        #expect(normal.diskUsedFraction > 0.93, "purgeable space must not mask >90% disk usage")

        let nilImportant = StorageGauge.volume(
            totalBytes: 245_000_000_000,
            freeBytes: 47_000_000_000,
            importantUsageBytes: nil
        )
        #expect(nilImportant.diskPurgeable == 0)
        #expect(nilImportant.diskAvailable == 47_000_000_000)

        let smallerImportant = StorageGauge.volume(
            totalBytes: 245_000_000_000,
            freeBytes: 47_000_000_000,
            importantUsageBytes: 40_000_000_000
        )
        #expect(smallerImportant.diskPurgeable == 0)
        #expect(smallerImportant.diskAvailable == 47_000_000_000)

        let overflowImportant = StorageGauge.volume(
            totalBytes: 245_000_000_000,
            freeBytes: 47_000_000_000,
            importantUsageBytes: 300_000_000_000
        )
        #expect(overflowImportant.diskAvailable == 245_000_000_000)
        #expect(overflowImportant.diskPurgeable == 198_000_000_000)

        let zero = StorageGauge.volume(totalBytes: 0, freeBytes: 0, importantUsageBytes: 100)
        #expect(zero.diskUsedFraction == 0)
        #expect(zero.diskPurgeable == 0)
    }

    @Test("tmutil local snapshot and brctl quota parsers handle empty and populated output")
    func parsers() {
        #expect(LocalSnapshots.parse("Snapshots for disk /:\n").isEmpty)
        #expect(LocalSnapshots.parse("""
            Snapshots for disk /:
            com.apple.TimeMachine.2026-12-10-180000.local
            com.apple.os.update-ABC123
            """) == [
            "com.apple.TimeMachine.2026-12-10-180000.local",
            "com.apple.os.update-ABC123",
        ])
        #expect(StorageGauge.parseICloudQuota("1063207866366 bytes of quota remaining in personal account\n") == 1_063_207_866_366)
        #expect(StorageGauge.parseICloudQuota("unexpected\n") == nil)
    }

    @Test("Tool.run delivers trailing lines without newline, bounds hangs with timeout, and reports missing binaries")
    func toolBounds() {
        var seen: [String] = []
        let tail = Tool.run("/usr/bin/printf", ["no-newline"], timeout: 5) { line in
            seen.append(String(line))
            return false
        }
        #expect(tail == .exited(0))
        #expect(seen == ["no-newline"])

        let timedOut = Tool.run("/bin/sleep", ["10"], timeout: 0.2)
        #expect(timedOut == .timedOut)

        let missing = Tool.run("/nonexistent/cloud-only-tool", [], timeout: 5)
        #expect(missing == .failedToLaunch)

        var linesRead = 0
        let stopped = Tool.run("/usr/bin/yes", ["cloud-only"], timeout: 5) { _ in
            linesRead += 1
            return linesRead >= 3
        }
        #expect(stopped == .stoppedEarly)
        #expect(linesRead == 3)
    }
}
