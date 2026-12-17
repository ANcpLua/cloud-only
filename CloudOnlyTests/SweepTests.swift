import FileProvider
import Foundation
import Testing
@testable import CloudOnly

/// A scripted iCloud. Every item says how it answers and what happens to its
/// bytes afterwards; the fake records every call so a test can assert what
/// the pipeline asked for and, just as important, what it never asked.
final class FakeCloud: @unchecked Sendable {
    struct Item {
        var bytes: Int64 = 4096
        var reply: EvictionReply = .accepted
        var state: ItemState? = ItemState()
        /// Bytes drop after an accepted API request.
        var dropsAfterAccept = true
        var brctlSucceeds = false
        /// Bytes drop after a successful brctl call.
        var dropsAfterBrctl = true
    }

    private let lock = NSLock()
    private var items: [String: Item]
    private var packages: Set<String>
    private(set) var evictCalls: [String] = []
    private(set) var brctlCalls: [String] = []
    private(set) var stateReads: [String] = []
    private(set) var directoryEvictCalls: [String] = []
    private(set) var queueReads = 0
    private(set) var finderCloseCalls = 0
    private var dropped: Set<String> = []
    /// Successive answers to `pendingQueue`; the last one repeats.
    private var queueReadings: [DownloadQueue?]
    private let directories: [String]
    private let finderWindows: Int?

    let root = "/r"

    init(_ items: [String: Item], packages: Set<String> = [],
         queue: [DownloadQueue?] = [.empty], directories: [String] = [], finderWindows: Int? = 0) {
        self.items = items
        self.packages = packages
        self.queueReadings = queue
        self.directories = directories
        self.finderWindows = finderWindows
    }

    /// The index holds files only; a package is scripted here for its reply
    /// but is not itself an entry.
    var entries: [String: IndexEntry] {
        items.filter { !packages.contains($0.key) }.mapValues { IndexEntry(bytes: $0.bytes, mtime: 0) }
    }

    /// Members drop when their package was accepted, or when brctl was run
    /// on the member itself.
    private func drop(_ path: String) { dropped.insert(path) }

    var cloud: Cloud {
        Cloud(
            evict: { [self] url in
                lock.withLock {
                    let path = url.path
                    evictCalls.append(path)
                    let scripted = items[path] ?? Item()
                    if scripted.reply == .accepted, scripted.dropsAfterAccept {
                        if packages.contains(path) {
                            items.keys.filter { $0.hasPrefix(path + "/") }.forEach(drop)
                        } else {
                            drop(path)
                        }
                    }
                    return scripted.reply
                }
            },
            evictWithBrctl: { [self] url in
                lock.withLock {
                    brctlCalls.append(url.path)
                    let scripted = items[url.path] ?? Item()
                    if scripted.brctlSucceeds, scripted.dropsAfterBrctl { drop(url.path) }
                    return scripted.brctlSucceeds
                }
            },
            state: { [self] url in
                lock.withLock {
                    stateReads.append(url.path)
                    guard let item = items[url.path] else { return ItemState() }
                    return item.state
                }
            },
            localBytes: { [self] path in
                lock.withLock { dropped.contains(path) ? 0 : (items[path]?.bytes ?? 0) }
            },
            isPackage: { [self] dir in lock.withLock { packages.contains(dir) } },
            settle: {},
            pendingQueue: { [self] in
                lock.withLock {
                    queueReads += 1
                    let reading = queueReadings.first
                    if queueReadings.count > 1 { queueReadings.removeFirst() }
                    return reading ?? nil
                }
            },
            evictDirectory: { [self] url in
                lock.withLock { directoryEvictCalls.append(url.path) }
                return true
            },
            subdirectories: { [self] dir in lock.withLock { dir == root ? directories : [] } },
            closeFinderWindowsOnDrive: { [self] in
                lock.withLock { finderCloseCalls += 1 }
                return finderWindows
            }
        )
    }

    func run() -> [ItemResult] {
        Sweep.run(entries, root: root, cloud: cloud)
    }

    func cancelQueue() -> QueueOutcome {
        QueueCancel.run(root: root, cloud: cloud)
    }
}

private func result(_ results: [ItemResult], _ path: String) -> ItemResult? {
    results.first { $0.path == path }
}

@Suite("Sweep pipeline")
struct SweepTests {
    @Test("An accepted request counts only once the bytes are seen to drop")
    func acceptedAndDropped() {
        let fake = FakeCloud(["/r/a.mov": .init(bytes: 1000)])
        #expect(fake.run() == [.evicted(path: "/r/a.mov", freed: 1000, viaBrctl: false)])
        #expect(fake.brctlCalls.isEmpty)
    }

    @Test("Accepted but unchanged falls back to brctl, and credits it")
    func acceptedSilentThenBrctl() {
        let fake = FakeCloud(["/r/a.mov": .init(bytes: 1000, dropsAfterAccept: false, brctlSucceeds: true)])
        #expect(fake.run() == [.evicted(path: "/r/a.mov", freed: 1000, viaBrctl: true)])
        #expect(fake.brctlCalls == ["/r/a.mov"])
    }

    @Test("Accepted, unchanged, brctl refused: held without a reason")
    func acceptedSilentAndBrctlRefused() {
        let fake = FakeCloud(["/r/a.mov": .init(dropsAfterAccept: false)])
        #expect(fake.run() == [.held(path: "/r/a.mov", hold: Hold(reason: .notEvictable))])
    }

    @Test("Accepted, unchanged, and iCloud reports an upload error")
    func acceptedSilentWithUploadError() {
        let state = ItemState(uploadError: "Couldn’t access your iCloud account.")
        let fake = FakeCloud(["/r/a.mov": .init(state: state, dropsAfterAccept: false)])
        #expect(fake.run() == [.held(path: "/r/a.mov", hold: Hold(reason: .uploadFailed, uploadError: state.uploadError))])
    }

    @Test("A refusal is explained by the item's own state", arguments: [
        (ItemState(uploadError: "Couldn’t access your iCloud account."), HoldReason.uploadFailed),
        (ItemState(isUploading: true), .uploading),
        (ItemState(isAlias: true), .keptLocal),
        (ItemState(isUploading: true, uploadError: "x"), .uploadFailed),
        (ItemState(), .notUploaded),
    ])
    func refusalReasons(state: ItemState, expected: HoldReason) {
        let fake = FakeCloud(["/r/a.mov": .init(reply: .refused, state: state)])
        #expect(fake.run() == [.held(path: "/r/a.mov", hold: Hold(reason: expected, uploadError: state.uploadError))])
        #expect(fake.brctlCalls.isEmpty, "a refusal is final for unuploaded, uploading, or alias items")
    }

    @Test("An uploaded non-alias item refused by the API falls back to brctl")
    func uploadedRefusalRescuedByBrctl() {
        let rescued = FakeCloud(["/r/a.mov": .init(bytes: 4096, reply: .refused, state: ItemState(isUploaded: true), brctlSucceeds: true)])
        #expect(rescued.run() == [.evicted(path: "/r/a.mov", freed: 4096, viaBrctl: true)])
        #expect(rescued.brctlCalls == ["/r/a.mov"])

        let stuck = FakeCloud(["/r/a.mov": .init(bytes: 4096, reply: .refused, state: ItemState(isUploaded: true), brctlSucceeds: false)])
        #expect(stuck.run() == [.held(path: "/r/a.mov", hold: Hold(reason: .keptLocal))])
        #expect(stuck.brctlCalls == ["/r/a.mov"])
    }

    @Test("A conflict is reported before anything is requested")
    func conflictShortCircuits() {
        let fake = FakeCloud(["/r/a.mov": .init(state: ItemState(hasConflict: true))])
        #expect(fake.run() == [.held(path: "/r/a.mov", hold: Hold(reason: .conflicted))])
        #expect(fake.evictCalls.isEmpty)
    }

    @Test("EBUSY means another app has the file open")
    func busy() {
        let fake = FakeCloud(["/r/a.mov": .init(reply: .busy)])
        #expect(fake.run() == [.held(path: "/r/a.mov", hold: Hold(reason: .inUse))])
    }

    @Test("An item the API disowns is handed to brctl")
    func unknownItemViaBrctl() {
        let fake = FakeCloud(["/r/a.mov": .init(bytes: 500, reply: .unknownItem, brctlSucceeds: true)])
        #expect(fake.run() == [.evicted(path: "/r/a.mov", freed: 500, viaBrctl: true)])
        #expect(fake.brctlCalls == ["/r/a.mov"], "asked exactly once, not again in the confirm phase")
    }

    @Test("An unreadable item has simply gone")
    func vanished() {
        let fake = FakeCloud(["/r/a.mov": .init(state: nil)])
        #expect(fake.run() == [.vanished(path: "/r/a.mov")])
        #expect(fake.evictCalls.isEmpty)
    }

    @Test("Package members are requested through the package, once, and never via brctl")
    func packageEvictedAsUnit() {
        let fake = FakeCloud([
            "/r/App.xcodeproj/project.pbxproj": .init(bytes: 100),
            "/r/App.xcodeproj/xcshareddata/scheme": .init(bytes: 50),
            "/r/App.xcodeproj": .init(),
        ], packages: ["/r/App.xcodeproj"])
        let results = fake.run()
        #expect(fake.evictCalls == ["/r/App.xcodeproj"])
        #expect(fake.brctlCalls.isEmpty)
        #expect(result(results, "/r/App.xcodeproj/project.pbxproj") == .evicted(path: "/r/App.xcodeproj/project.pbxproj", freed: 100, viaBrctl: false))
        #expect(result(results, "/r/App.xcodeproj/xcshareddata/scheme") == .evicted(path: "/r/App.xcodeproj/xcshareddata/scheme", freed: 50, viaBrctl: false))
        #expect(results.count == 2, "the package itself is not a file in the index")
    }

    @Test("A package that is accepted but keeps its bytes is reported as such, without brctl")
    func packageSilent() {
        let fake = FakeCloud([
            "/r/App.xcodeproj/project.pbxproj": .init(),
            "/r/App.xcodeproj": .init(dropsAfterAccept: false),
        ], packages: ["/r/App.xcodeproj"])
        #expect(fake.run() == [.held(path: "/r/App.xcodeproj/project.pbxproj", hold: Hold(reason: .packageMember))])
        #expect(fake.brctlCalls.isEmpty)
    }

    @Test("A refused package passes its own state on to every member")
    func packageRefused() {
        let fake = FakeCloud([
            "/r/App.xcodeproj/a": .init(),
            "/r/App.xcodeproj/b": .init(),
            "/r/App.xcodeproj": .init(reply: .refused, state: ItemState(isUploading: true)),
        ], packages: ["/r/App.xcodeproj"])
        let results = fake.run()
        #expect(results.count == 2)
        #expect(results.allSatisfy { $0 == .held(path: $0.path, hold: Hold(reason: .uploading)) })
    }

    @Test("Stopping mid-run returns what was decided and confirms nothing")
    func stops() {
        let fake = FakeCloud(["/r/a": .init(), "/r/b": .init()])
        var calls = 0
        let results = Sweep.run(fake.entries, root: fake.root, cloud: fake.cloud, shouldContinue: {
            calls += 1
            return calls <= 1
        })
        #expect(results.isEmpty)
        #expect(fake.evictCalls.count == 1)
    }

    @Test("Progress is reported per file and ends at the total")
    func progress() {
        let fake = FakeCloud(["/r/a": .init(), "/r/b": .init(), "/r/P.app/c": .init(), "/r/P.app": .init()], packages: ["/r/P.app"])
        var seen: [(Int, Int)] = []
        _ = Sweep.run(fake.entries, root: fake.root, cloud: fake.cloud, progress: { seen.append(($0, $1)) })
        #expect(seen.map(\.0) == [1, 2, 3])
        #expect(seen.allSatisfy { $0.1 == 3 })
    }
}

@Suite("Queue cancel")
struct QueueCancelTests {
    static let queued = DownloadQueue(completedBytes: 133_000_000, totalBytes: 30_400_000_000)

    @Test("Nothing queued: nothing is asked, Finder is left alone")
    func empty() {
        let fake = FakeCloud([:], queue: [.empty], directories: ["/r/vids"])
        let outcome = fake.cancelQueue()
        #expect(outcome.verdict == .empty)
        #expect(outcome.after == .empty)
        #expect(fake.directoryEvictCalls.isEmpty)
        #expect(fake.finderCloseCalls == 0)
        #expect(fake.queueReads == 1, "one reading is enough when it is empty")
    }

    @Test("An unreadable queue is reported as unknown and nothing is asked")
    func unreadable() {
        let fake = FakeCloud([:], queue: [nil], directories: ["/r/vids"])
        #expect(fake.cancelQueue() == QueueOutcome(verdict: .unknown))
        #expect(fake.directoryEvictCalls.isEmpty)
    }

    @Test("Queued: Finder windows close, root first then every top-level folder, then a second reading")
    func cancelled() {
        let fake = FakeCloud([:], queue: [Self.queued, .empty],
                             directories: ["/r/Desktop", "/r/vids"], finderWindows: 2)
        let outcome = fake.cancelQueue()
        #expect(outcome.verdict == .cancelled(bytes: 30_267_000_000))
        #expect(outcome.directoriesAsked == 3)
        #expect(outcome.finderWindowsClosed == 2)
        #expect(outcome.after == .empty)
        #expect(fake.directoryEvictCalls == ["/r", "/r/Desktop", "/r/vids"])
        #expect(fake.finderCloseCalls == 1)
        #expect(fake.queueReads == 2)
        #expect(outcome.summary == "Cancelled \(ByteText.string(30_267_000_000)) of downloads iCloud had queued. Closed 2 Finder windows on iCloud Drive.")
    }

    @Test("Packages among the top-level folders are skipped, plain folders with a dot are not")
    func packagesSkipped() {
        let fake = FakeCloud(["/r/App.xcodeproj": .init()], packages: ["/r/App.xcodeproj"],
                             queue: [Self.queued, .empty], directories: ["/r/App.xcodeproj", "/r/v1.2", "/r/vids"])
        let outcome = fake.cancelQueue()
        #expect(fake.directoryEvictCalls == ["/r", "/r/v1.2", "/r/vids"])
        #expect(outcome.directoriesAsked == 3)
    }

    @Test("A queue that only shrinks says so and asks for another run")
    func reduced() {
        let half = DownloadQueue(completedBytes: 133_000_000, totalBytes: 15_543_000_000)
        let fake = FakeCloud([:], queue: [Self.queued, half], directories: [])
        let outcome = fake.cancelQueue()
        #expect(outcome.verdict == .reduced(from: 30_267_000_000, to: 15_410_000_000))
        #expect(outcome.summary.hasPrefix("Cut iCloud's download queue from \(ByteText.string(30_267_000_000)) to \(ByteText.string(15_410_000_000)). Close any Finder window"))
    }

    @Test("A queue that does not move is reported unchanged, and a refused Finder is named")
    func unchanged() {
        let fake = FakeCloud([:], queue: [Self.queued, Self.queued], directories: [], finderWindows: nil)
        let outcome = fake.cancelQueue()
        #expect(outcome.verdict == .unchanged(bytes: 30_267_000_000))
        #expect(outcome.finderWindowsClosed == nil)
        #expect(outcome.summary.contains("iCloud still has \(ByteText.string(30_267_000_000)) queued."))
        #expect(outcome.summary.contains("allow Cloud Only to control Finder"))
    }

    @Test("Losing the second reading is unknown, not success")
    func secondReadingLost() {
        let fake = FakeCloud([:], queue: [Self.queued, nil], directories: [])
        #expect(fake.cancelQueue().verdict == .unknown)
    }

    @Test("Stopping mid-run asks no further folder")
    func stops() {
        let fake = FakeCloud([:], queue: [Self.queued, .empty], directories: ["/r/a", "/r/b"])
        var calls = 0
        _ = QueueCancel.run(root: fake.root, cloud: fake.cloud, shouldContinue: { calls += 1; return calls <= 1 })
        #expect(fake.directoryEvictCalls == ["/r"])
    }
}

@Suite("Download queue parsing")
struct DownloadQueueTests {
    @Test("The fileproviderctl line with a Completed fragment yields both numbers")
    func queued() {
        let line = "    + download progress: <gprogress:NSProgressFileOperationKindDownloading pp:<NSProgress: 0xc6b0c3500> : Parent: 0x0 (portion: 0) / Fraction completed: 0.0000 / Completed: 133036787 of 15410095768   url:~/L{5}y/M{14}s>"
        #expect(DownloadQueue.parse(line: Substring(line)) == DownloadQueue(completedBytes: 133_036_787, totalBytes: 15_410_095_768))
    }

    @Test("The same line without the fragment is an empty queue")
    func empty() {
        let line = "    + download progress: <gprogress:NSProgressFileOperationKindDownloading url:~/L{5}y/M{14}s>"
        #expect(DownloadQueue.parse(line: Substring(line)) == .empty)
    }

    @Test("Any other line is not a reading")
    func other() {
        #expect(DownloadQueue.parse(line: "    + upload progress: <gprogress:NSProgressFileOperationKindUploading>") == nil)
        #expect(DownloadQueue.parse(line: "sync engine state:") == nil)
    }

    @Test("Pending is total minus completed, never negative")
    func pending() {
        #expect(DownloadQueue(completedBytes: 10, totalBytes: 25).pendingBytes == 15)
        #expect(DownloadQueue(completedBytes: 30, totalBytes: 25).pendingBytes == 0)
        #expect(DownloadQueue(completedBytes: 30, totalBytes: 25).isEmpty)
    }
}

@Suite("Plan")
struct PlanTests {
    @Test("Only extension-bearing folders are asked, each once, nearest package wins")
    func enclosingPackage() {
        var asked: [String] = []
        let plan = Sweep.Plan(
            paths: ["/r/Cloud Only/App.xcodeproj/project.pbxproj",
                    "/r/Cloud Only/App.xcodeproj/xcshareddata/s",
                    "/r/Desktop/Desktop - Mac/notes.txt",
                    "/r/v1.2/Thing.app/Contents/MacOS/Thing",
                    "/elsewhere/a.txt"],
            root: "/r",
            isPackage: { dir in
                asked.append(dir)
                return dir.hasSuffix(".xcodeproj") || dir.hasSuffix(".app")
            })
        #expect(plan.plain == ["/elsewhere/a.txt", "/r/Desktop/Desktop - Mac/notes.txt"])
        #expect(plan.packages == [
            "/r/Cloud Only/App.xcodeproj": ["/r/Cloud Only/App.xcodeproj/project.pbxproj", "/r/Cloud Only/App.xcodeproj/xcshareddata/s"],
            "/r/v1.2/Thing.app": ["/r/v1.2/Thing.app/Contents/MacOS/Thing"],
        ])
        #expect(!asked.contains("/r/Desktop/Desktop - Mac"))
        #expect(asked.filter { $0 == "/r/Cloud Only/App.xcodeproj" }.count == 1)
        #expect(asked.contains("/r/v1.2"))
    }
}

@Suite("Eviction reply")
struct EvictionReplyTests {
    @Test("Errors map to replies through any wrapping")
    func mapping() {
        func wrapped(_ domain: String, _ code: Int) -> NSError {
            NSError(domain: NSCocoaErrorDomain, code: 512,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: domain, code: code)])
        }
        #expect(EvictionReply(wrapped(NSFileProviderError.errorDomain, NSFileProviderError.nonEvictable.rawValue)) == .refused)
        #expect(EvictionReply(NSError(domain: NSFileProviderError.errorDomain, code: NSFileProviderError.nonEvictableChildren.rawValue)) == .refused)
        #expect(EvictionReply(wrapped(NSPOSIXErrorDomain, Int(EBUSY))) == .busy)
        #expect(EvictionReply(NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)) == .unknownItem)
        #expect(EvictionReply(NSError(domain: "Other", code: 7)) == .failed(domain: "Other", code: 7))
    }

    @Test("nonEvictable is still -2008")
    func code() {
        #expect(NSFileProviderError.nonEvictable.rawValue == -2008)
    }
}

@Suite("Reporting")
struct ReportingTests {
    /// Three unrelated holds at once. Each is named, largest first, and files
    /// are named only where a name is actionable.
    static func mixedStats() -> DriveStats {
        let entries: [String: IndexEntry] = [
            "/r/a.mp4": IndexEntry(bytes: 5_000_000_000, mtime: 0),
            "/r/b.mp4": IndexEntry(bytes: 3_500_000_000, mtime: 0),
            "/r/Desktop/x alias": IndexEntry(bytes: 4096, mtime: 0),
            "/r/Desktop/y alias": IndexEntry(bytes: 4096, mtime: 0),
            "/r/App.xcodeproj/project.pbxproj": IndexEntry(bytes: 20_480, mtime: 0),
            "/r/free.bin": IndexEntry(bytes: 1_000, mtime: 0),
        ]
        let error = "Couldn’t access your iCloud account."
        let holds: [String: Hold] = [
            "/r/a.mp4": Hold(reason: .uploadFailed, uploadError: error),
            "/r/b.mp4": Hold(reason: .uploadFailed, uploadError: error),
            "/r/Desktop/x alias": Hold(reason: .keptLocal),
            "/r/Desktop/y alias": Hold(reason: .keptLocal),
            "/r/App.xcodeproj/project.pbxproj": Hold(reason: .packageMember),
        ]
        return DriveStats(entries: entries, holds: holds, uploadStateKnown: true, scannedAt: nil, root: "/r")
    }

    @Test("Stats split local bytes into evictable plus held, per reason")
    func statsInvariant() {
        let stats = Self.mixedStats()
        #expect(stats.evictableBytes + stats.heldBytes == stats.localBytes)
        #expect(stats.evictableFileCount == 1)
        #expect(stats.heldFileCount == 5)
        #expect(stats.holds.map(\.reason) == [.uploadFailed, .packageMember, .keptLocal])
        #expect(stats.holds[0].uploadError == "Couldn’t access your iCloud account.")
        #expect(stats.holds[2].examples == ["x alias", "y alias"])
        #expect(stats.folders == [FolderUsage(name: "App.xcodeproj", bytes: 20_480), FolderUsage(name: "Desktop", bytes: 8192)])
    }

    @Test("The summary names every reason and only useful files")
    func summary() {
        let outcome = SweepOutcome(trigger: .manual, results: [], stats: Self.mixedStats())
        let text = outcome.summary
        // Formatted through the same formatter: the decimal separator follows the locale.
        #expect(text.hasPrefix("No space was freed. \(ByteText.string(8_500_000_000)) across 2 files can't be removed yet: upload failed (Couldn’t access your iCloud account.)."))
        #expect(text.contains("20 KB in 1 file can't be removed yet: inside a package (project.pbxproj)."))
        #expect(text.contains("8 KB across 2 files can't be removed yet: kept local by iCloud (x alias, y alias)."))
        #expect(!text.contains("a.mp4"))
        #expect(!outcome.summary(hidingNames: true).contains("project.pbxproj"))
        #expect(Self.mixedStats().blockedExplanation?.contains("tried to upload") == true)
    }

    @Test("The outcome folds results into freed bytes and counts")
    func outcomeFold() {
        let outcome = SweepOutcome(trigger: .manual, results: [
            .evicted(path: "/r/a", freed: 10, viaBrctl: false),
            .evicted(path: "/r/b", freed: 5, viaBrctl: true),
            .held(path: "/r/c", hold: Hold(reason: .notUploaded)),
            .vanished(path: "/r/d"),
        ], stats: DriveStats())
        #expect(outcome.freedBytes == 15)
        #expect(outcome.evictedCount == 2)
        #expect(outcome.brctlFallbackCount == 1)
        #expect(outcome.summary == "Freed 15 bytes from 2 files.")
    }

    @Test("The queue's sentence follows the removal sentence, and stands alone for a cancel")
    func queueSentence() {
        let queue = QueueOutcome(verdict: .cancelled(bytes: 1_000), directoriesAsked: 2, finderWindowsClosed: 0)
        let manual = SweepOutcome(trigger: .manual, results: [.evicted(path: "/r/a", freed: 10, viaBrctl: false)],
                                  stats: DriveStats(), queue: queue)
        #expect(manual.summary == "Freed 10 bytes from 1 file. Cancelled 1 KB of downloads iCloud had queued.")
        let cancel = SweepOutcome(trigger: .cancelQueue, results: [], stats: DriveStats(), queue: queue)
        #expect(cancel.summary == "Cancelled 1 KB of downloads iCloud had queued.")
        #expect(!SweepOutcome.Trigger.cancelQueue.removesFiles)
        #expect(SweepOutcome.Trigger.watchdog.removesFiles)
    }

    @Test("Every hold reason has text", arguments: HoldReason.allCases)
    func reasonText(_ reason: HoldReason) {
        #expect(!reason.summary.isEmpty)
    }

    @Test("Stats survive a round trip")
    func roundTrip() throws {
        let stats = Self.mixedStats()
        let decoded = try JSONDecoder().decode(DriveStats.self, from: JSONEncoder().encode(stats))
        #expect(decoded == stats)
    }
}
