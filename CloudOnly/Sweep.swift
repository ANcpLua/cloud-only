import Foundation

// MARK: - Vocabulary

/// Why a local copy stays on this Mac. Each case is a state iCloud reported,
/// never a guess.
enum HoldReason: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// Not uploaded yet, and iCloud reports no error.
    case notUploaded
    case uploading
    /// iCloud tried to upload and reports an error; the text is in `Hold`.
    case uploadFailed
    case conflicted
    /// APFS could not purge the content because a process has it open.
    case inUse
    /// Uploaded, yet iCloud still refuses. Finder aliases behave this way:
    /// the provider keeps them local by design.
    case keptLocal
    /// Inside a package (.xcodeproj, .app, ...). macOS only evicts a package
    /// as a unit, and it did not release this one.
    case packageMember
    /// The request was accepted, nothing changed, and iCloud gave no reason.
    case notEvictable

    var summary: String {
        switch self {
        case .notUploaded: "waiting to upload"
        case .uploading: "uploading now"
        case .uploadFailed: "upload failed"
        case .conflicted: "has a sync conflict"
        case .inUse: "open in another app"
        case .keptLocal: "kept local by iCloud"
        case .packageMember: "inside a package"
        case .notEvictable: "iCloud won't release it"
        }
    }

    /// Reasons where naming the file helps, because the fix is per file.
    var namesAreUseful: Bool {
        switch self {
        case .conflicted, .inUse, .keptLocal, .packageMember, .notEvictable: true
        case .notUploaded, .uploading, .uploadFailed: false
        }
    }

    /// iCloud said no (-2008). The item's own state says which kind of no.
    static func forRefusal(_ state: ItemState) -> HoldReason {
        if state.uploadError != nil { return .uploadFailed }
        if state.isUploading { return .uploading }
        if state.isAlias || state.isUploaded { return .keptLocal }
        return .notUploaded
    }

    /// iCloud accepted the request and nothing happened.
    static func forSilence(_ state: ItemState, inPackage: Bool) -> HoldReason {
        if inPackage { return .packageMember }
        if state.uploadError != nil { return .uploadFailed }
        return .notEvictable
    }
}

struct Hold: Codable, Equatable, Sendable {
    var reason: HoldReason
    var uploadError: String?
}

/// One sweep's verdict on one file.
enum ItemResult: Equatable, Sendable {
    case evicted(path: String, freed: Int64, viaBrctl: Bool)
    case held(path: String, hold: Hold)
    /// No longer occupies local space, and nothing here caused that.
    case vanished(path: String)

    var path: String {
        switch self {
        case .evicted(let path, _, _), .held(let path, _), .vanished(let path): path
        }
    }
}

// MARK: - The pipeline

/// Removes the local copies iCloud has confirmed it holds, and says exactly
/// what happened to every file it was given.
///
/// Three phases, each a function of the previous one's output:
/// 1. `plan` splits the files into plain items and package members.
/// 2. `ask` sends each request and turns the reply into either a verdict or
///    a pending observation.
/// 3. `confirm` watches the pending ones for a real drop in allocated bytes,
///    tries bird's own tool on the stragglers, and settles the rest.
///
/// A request that returned proves nothing: only an observed drop counts.
enum Sweep {
    static let observationRounds = 4

    static func run(
        _ entries: [String: IndexEntry],
        root: String,
        cloud: Cloud,
        shouldContinue: () -> Bool = { true },
        progress: (Int, Int) -> Void = { _, _ in }
    ) -> [ItemResult] {
        let plan = Plan(paths: Array(entries.keys), root: root, isPackage: cloud.isPackage)
        let total = plan.plain.count + plan.packages.values.reduce(0) { $0 + $1.count }
        var done = 0
        var results: [ItemResult] = []
        var pending: [Pending] = []

        func record(_ request: Request) {
            switch request {
            case .done(let result): results.append(result)
            case .pending(let item): pending.append(item)
            }
        }

        for path in plan.plain {
            guard shouldContinue(), let entry = entries[path] else { break }
            record(ask(path, bytes: entry.bytes, cloud: cloud))
            done += 1
            progress(done, total)
        }
        for (package, members) in plan.packages.sorted(by: { $0.key < $1.key }) {
            guard shouldContinue() else { break }
            askPackage(package, members: members, entries: entries, cloud: cloud).forEach(record)
            done += members.count
            progress(done, total)
        }
        guard shouldContinue() else { return results }
        return results + confirm(pending, cloud: cloud)
    }

    // MARK: Plan

    struct Plan: Equatable {
        var plain: [String] = []
        var packages: [String: [String]] = [:]

        /// Only directories carrying an extension are asked whether they are
        /// packages: that is the only way a folder becomes one, and it keeps
        /// the lookups to a handful. Each directory is asked once.
        init(paths: [String], root: String, isPackage: (String) -> Bool) {
            var known: [String: Bool] = [:]
            for path in paths.sorted() {
                if let package = Self.enclosingPackage(of: path, below: root, isPackage: { dir in
                    if let cached = known[dir] { return cached }
                    let value = isPackage(dir)
                    known[dir] = value
                    return value
                }) {
                    packages[package, default: []].append(path)
                } else {
                    plain.append(path)
                }
            }
        }

        static func enclosingPackage(
            of path: String, below root: String, isPackage: (String) -> Bool
        ) -> String? {
            guard path.hasPrefix(root) else { return nil }
            var dir = root
            for part in path.dropFirst(root.count).split(separator: "/").dropLast() {
                dir += "/" + part
                if part.dropFirst().contains("."), isPackage(dir) { return dir }
            }
            return nil
        }
    }

    // MARK: Ask

    struct Pending: Equatable {
        let path: String
        let bytesBefore: Int64
        let state: ItemState
        /// Members of a package are never handed to brctl: it crashes on them.
        let inPackage: Bool
        /// brctl has already been asked; a drop from here on is its doing.
        var viaBrctl = false
        var brctlAllowed: Bool { !inPackage && !viaBrctl }
    }

    enum Request: Equatable {
        case done(ItemResult)
        case pending(Pending)
    }

    static func ask(_ path: String, bytes: Int64, cloud: Cloud) -> Request {
        let url = URL(fileURLWithPath: path)
        guard let state = cloud.state(url) else { return .done(.vanished(path: path)) }
        if state.hasConflict {
            return .done(.held(path: path, hold: Hold(reason: .conflicted)))
        }
        let pending = Pending(path: path, bytesBefore: bytes, state: state, inPackage: false)
        switch cloud.evict(url) {
        case .accepted:
            return .pending(pending)
        case .refused:
            let reason = HoldReason.forRefusal(state)
            if reason == .keptLocal, !state.isAlias {
                // Uploaded non-alias files can be refused by FileProvider (-2008)
                // when pinned or stale, yet brctl evicts them cleanly.
                var viaBrctl = pending
                viaBrctl.viaBrctl = true
                return cloud.evictWithBrctl(url)
                    ? .pending(viaBrctl)
                    : .done(.held(path: path, hold: Hold(reason: .keptLocal, uploadError: state.uploadError)))
            }
            return .done(.held(path: path, hold: Hold(reason: reason, uploadError: state.uploadError)))
        case .busy:
            return .done(.held(path: path, hold: Hold(reason: .inUse)))
        case .unknownItem, .failed:
            // bird still evicts files the API claims not to know.
            var viaBrctl = pending
            viaBrctl.viaBrctl = true
            return cloud.evictWithBrctl(url)
                ? .pending(viaBrctl)
                : .done(.held(path: path, hold: Hold(reason: .forSilence(state, inPackage: false),
                                                     uploadError: state.uploadError)))
        }
    }

    /// A package is one item to macOS: the API rejects its members with
    /// "doesn't exist" and brctl crashes on them. So the package itself is
    /// requested, once, through the API only, and every member is then
    /// observed on its own.
    static func askPackage(
        _ package: String, members: [String], entries: [String: IndexEntry], cloud: Cloud
    ) -> [Request] {
        let url = URL(fileURLWithPath: package, isDirectory: true)
        let state = cloud.state(url) ?? ItemState()
        let hold: Hold
        switch cloud.evict(url) {
        case .accepted:
            return members.compactMap { path in
                entries[path].map { .pending(Pending(path: path, bytesBefore: $0.bytes, state: state, inPackage: true)) }
            }
        case .refused:
            hold = Hold(reason: .forRefusal(state), uploadError: state.uploadError)
        case .busy:
            hold = Hold(reason: .inUse)
        case .unknownItem, .failed:
            hold = Hold(reason: .packageMember)
        }
        return members.map { .done(.held(path: $0, hold: hold)) }
    }

    // MARK: Confirm

    static func confirm(_ pending: [Pending], cloud: Cloud) -> [ItemResult] {
        let (evicted, stragglers) = observe(pending, cloud: cloud)
        // The API often returns without doing anything for files whose
        // metadata is stale; bird's own tool succeeds where it no-ops.
        let retried: [Pending] = stragglers.compactMap { item in
            guard item.brctlAllowed, cloud.evictWithBrctl(URL(fileURLWithPath: item.path)) else { return nil }
            var item = item
            item.viaBrctl = true
            return item
        }
        let (rescued, silent) = observe(retried, cloud: cloud)
        let retriedPaths = Set(retried.map(\.path))
        let settled = stragglers.filter { !retriedPaths.contains($0.path) } + silent
        return evicted + rescued + settled.map {
            .held(path: $0.path, hold: Hold(reason: .forSilence($0.state, inPackage: $0.inPackage),
                                            uploadError: $0.state.uploadError))
        }
    }

    /// Watches the whole batch for a few rounds instead of each file in turn,
    /// so a hundred files cost seconds, not minutes.
    static func observe(_ pending: [Pending], cloud: Cloud) -> (dropped: [ItemResult], remaining: [Pending]) {
        var remaining = pending
        var dropped: [ItemResult] = []
        for round in 0..<observationRounds where !remaining.isEmpty {
            if round > 0 { cloud.settle() }
            remaining = remaining.filter { item in
                let after = cloud.localBytes(item.path)
                guard after < item.bytesBefore else { return true }
                dropped.append(.evicted(path: item.path, freed: item.bytesBefore - after, viaBrctl: item.viaBrctl))
                return false
            }
        }
        return (dropped, remaining)
    }
}

// MARK: - The queue

/// What one pass at bird's download queue found and did.
///
/// Read, then act only if something is queued, then read again. The verdict
/// compares the two readings; the requests in between prove nothing.
struct QueueOutcome: Equatable, Sendable {
    enum Verdict: Equatable, Sendable {
        /// fileproviderd did not answer in time.
        case unknown
        /// Nothing was queued; nothing was asked.
        case empty
        case cancelled(bytes: Int64)
        case reduced(from: Int64, to: Int64)
        case unchanged(bytes: Int64)
    }

    var verdict: Verdict
    /// Root plus every top-level folder that is not a package.
    var directoriesAsked = 0
    /// Finder windows on iCloud Drive that were closed; nil when Finder could
    /// not be asked.
    var finderWindowsClosed: Int?
    /// The reading after the pass, for the UI.
    var after: DownloadQueue?

    var summary: String {
        var sentences: [String] = []
        switch verdict {
        case .unknown:
            sentences.append("Couldn't read iCloud's download queue.")
        case .empty:
            sentences.append("iCloud has nothing queued for download.")
        case .cancelled(let bytes):
            sentences.append("Cancelled \(ByteText.string(bytes)) of downloads iCloud had queued.")
        case .reduced(let from, let to):
            sentences.append("Cut iCloud's download queue from \(ByteText.string(from)) to \(ByteText.string(to)). \(Self.retryAdvice)")
        case .unchanged(let bytes):
            sentences.append("iCloud still has \(ByteText.string(bytes)) queued. \(Self.retryAdvice)")
        }
        if let closed = finderWindowsClosed, closed > 0 {
            sentences.append(closed == 1 ? "Closed 1 Finder window on iCloud Drive." : "Closed \(closed) Finder windows on iCloud Drive.")
        } else if finderWindowsClosed == nil, verdict != .empty, verdict != .unknown {
            sentences.append("Finder could not be asked to close its iCloud Drive windows; allow Cloud Only to control Finder in System Settings > Privacy & Security > Automation.")
        }
        return sentences.joined(separator: " ")
    }

    static let retryAdvice = "Close any Finder window showing iCloud Drive and run this again."
}

/// Pulls queued downloads back out of bird's queue.
///
/// Measured on Tahoe 26.6: `brctl evict` on the Drive root halves the queue,
/// the same on every top-level folder clears the rest. Per-file eviction of
/// queued placeholders and restarting Finder, fileproviderd or bird change
/// nothing. A Finder window left on the folder re-queues it, so those are
/// closed first.
enum QueueCancel {
    static func run(root: String, cloud: Cloud, shouldContinue: () -> Bool = { true }) -> QueueOutcome {
        guard let before = cloud.pendingQueue() else { return QueueOutcome(verdict: .unknown) }
        guard !before.isEmpty else { return QueueOutcome(verdict: .empty, after: before) }

        let closed = cloud.closeFinderWindowsOnDrive()
        var asked = 0
        for dir in [root] + cloud.subdirectories(root) where shouldContinue() {
            // Only extension-bearing folders can be packages; asking every
            // folder would be one lookup per folder for nothing.
            let name = (dir as NSString).lastPathComponent
            if dir != root, name.dropFirst().contains("."), cloud.isPackage(dir) { continue }
            _ = cloud.evictDirectory(URL(fileURLWithPath: dir, isDirectory: true))
            asked += 1
        }
        cloud.settle()

        let after = cloud.pendingQueue()
        let verdict: QueueOutcome.Verdict
        switch after?.pendingBytes {
        case nil: verdict = .unknown
        case 0: verdict = .cancelled(bytes: before.pendingBytes)
        case let remaining? where remaining < before.pendingBytes: verdict = .reduced(from: before.pendingBytes, to: remaining)
        case let remaining?: verdict = .unchanged(bytes: remaining)
        }
        return QueueOutcome(verdict: verdict, directoriesAsked: asked, finderWindowsClosed: closed, after: after)
    }
}

// MARK: - Orphaned ClonedFiles cache

/// Single-flight lock and hard cooldown preventing `bird` restart loops.
final class ClonedFilesCooldownGate: @unchecked Sendable {
    enum Entry: Equatable {
        case acquired
        case inFlight
        case cooldown(remainingSeconds: Int)
    }

    private let lock = NSLock()
    private let cooldown: TimeInterval
    private let now: @Sendable () -> Date
    private var inFlight = false
    private var lastAttempt: Date?

    init(cooldown: TimeInterval = 30 * 60, now: @escaping @Sendable () -> Date = Date.init) {
        self.cooldown = max(0, cooldown)
        self.now = now
    }

    func begin() -> Entry {
        lock.withLock {
            if inFlight { return .inFlight }
            let current = now()
            if let lastAttempt {
                let elapsed = current.timeIntervalSince(lastAttempt)
                if elapsed < cooldown {
                    return .cooldown(remainingSeconds: max(1, Int(ceil(cooldown - elapsed))))
                }
            }
            inFlight = true
            return .acquired
        }
    }

    /// Stamps an attempt right before any rename or `bird` restart so an aborted
    /// or failed run cannot retry in a loop.
    func recordAttempt() {
        lock.withLock { lastAttempt = now() }
    }

    func end() {
        lock.withLock { inFlight = false }
    }
}

/// What one safe `ClonedFiles` check and cleanup pass observed and did.
struct ClonedFilesOutcome: Equatable, Sendable {
    enum Verdict: Equatable, Sendable {
        case nothingToClean
        case belowThreshold(bytes: Int64, threshold: Int64)
        case inFlight
        case cooldownActive(remainingSeconds: Int)
        case syncStatusUnavailable(bytes: Int64)
        case skippedSyncActive(bytes: Int64, activeContainers: Int, activeItems: Int)
        case abortedNotIdleAfterRestart(stagedBytes: Int64)
        case failed(stage: String, bytes: Int64)
        case cleaned(removedBytes: Int64, realFreeBefore: Int64, realFreeAfter: Int64, localSnapshots: [String])
    }

    var verdict: Verdict
    var birdRestarted = false

    /// Sentence shown when cleanup was explicitly requested (`.cleanCache`).
    var summary: String {
        switch verdict {
        case .nothingToClean:
            return "No orphaned iCloud upload cache found."
        case .belowThreshold(let bytes, let threshold):
            return "iCloud upload cache is \(ByteText.string(bytes)) (below the \(ByteText.string(threshold)) cleanup threshold); left untouched."
        case .inFlight:
            return "An iCloud upload cache cleanup is already in progress."
        case .cooldownActive(let seconds):
            let minutes = max(1, (seconds + 59) / 60)
            let unit = minutes == 1 ? "minute" : "minutes"
            return "Skipped iCloud upload cache cleanup during cooldown (try again in about \(minutes) \(unit))."
        case .syncStatusUnavailable(let bytes):
            return "Found \(ByteText.string(bytes)) in iCloud upload cache, but couldn't verify iCloud sync status; left untouched."
        case .skippedSyncActive(let bytes, _, _):
            return "Found \(ByteText.string(bytes)) in iCloud upload cache, but iCloud sync is active; waiting until idle."
        case .abortedNotIdleAfterRestart(let stagedBytes):
            return "Staged \(ByteText.string(stagedBytes)) of iCloud upload cache, but iCloud did not return idle in time; left staged for safety."
        case .failed(let stage, let bytes):
            return "Stopped iCloud upload cache cleanup (\(ByteText.string(bytes))) at stage \(stage)."
        case .cleaned(let removedBytes, let before, let after, let snapshots):
            var parts = ["Cleaned \(ByteText.string(removedBytes)) of orphaned iCloud upload cache"]
            let delta = after - before
            if delta > 0 {
                parts[0] += " (real free space rose by \(ByteText.string(delta)) to \(ByteText.string(after)))."
            } else {
                parts[0] += "."
            }
            if !snapshots.isEmpty {
                let count = snapshots.count
                let noun = count == 1 ? "local APFS snapshot" : "local APFS snapshots"
                parts.append("\(count) \(noun) may pin freed blocks until macOS expires them.")
            }
            return parts.joined(separator: " ")
        }
    }

    /// Sentence appended to a general sweep (`.manual` / `.headless` / `.watchdog`).
    /// Quiet no-ops return nil so healthy runs stay concise.
    var detailForSweepSummary: String? {
        switch verdict {
        case .nothingToClean, .belowThreshold: nil
        default: summary
        }
    }
}

/// Safely cleans orphaned `~/Library/Caches/CloudKit/com.apple.bird/*/MMCS/ClonedFiles`.
///
/// Strict no-op when absent or below `minimumBytes` (zero `brctl` or `bird` calls).
/// Otherwise verifies `brctl status` is idle across all containers, stage-renames
/// `ClonedFiles` -> `ClonedFiles.old`, restarts `bird` at most once, verifies
/// idle within bounded attempts, deletes staged directories, and re-measures
/// real free space plus local APFS snapshots.
enum ClonedFilesCleanup {
    static let defaultMinimumBytes: Int64 = 100_000_000
    static let defaultMaxIdleChecks = 6

    static func run(
        cloud: Cloud,
        gate: ClonedFilesCooldownGate,
        minimumBytes: Int64 = defaultMinimumBytes,
        maxIdleChecks: Int = defaultMaxIdleChecks,
        shouldContinue: () -> Bool = { true }
    ) -> ClonedFilesOutcome {
        switch gate.begin() {
        case .acquired:
            break
        case .inFlight:
            return ClonedFilesOutcome(verdict: .inFlight)
        case .cooldown(let remaining):
            return ClonedFilesOutcome(verdict: .cooldownActive(remainingSeconds: remaining))
        }
        defer { gate.end() }

        let targets = cloud.clonedFilesTargets()
        let totalBytes = targets.reduce(Int64(0)) { $0 + $1.totalBytes }
        guard totalBytes > 0 else {
            return ClonedFilesOutcome(verdict: .nothingToClean)
        }
        guard totalBytes >= minimumBytes else {
            return ClonedFilesOutcome(verdict: .belowThreshold(bytes: totalBytes, threshold: minimumBytes))
        }

        guard shouldContinue() else {
            return ClonedFilesOutcome(verdict: .failed(stage: "cancelled", bytes: totalBytes))
        }
        guard let beforeStatus = cloud.syncStatus() else {
            return ClonedFilesOutcome(verdict: .syncStatusUnavailable(bytes: totalBytes))
        }
        guard beforeStatus.isIdle else {
            return ClonedFilesOutcome(verdict: .skippedSyncActive(
                bytes: totalBytes,
                activeContainers: beforeStatus.activeContainers.count,
                activeItems: beforeStatus.activeItemLines
            ))
        }

        let freeBefore = cloud.realFreeBytes()
        gate.recordAttempt()

        var stagedToDelete: [(path: String, bytes: Int64)] = []
        var preRemovedBytes: Int64 = 0
        var needsBirdRestart = false

        for target in targets {
            guard shouldContinue() else {
                return ClonedFilesOutcome(verdict: .failed(stage: "cancelled", bytes: totalBytes))
            }
            if target.stagedBytes > 0 {
                if target.activeBytes > 0 {
                    guard cloud.removeDirectory(target.stagedPath) else {
                        return ClonedFilesOutcome(verdict: .failed(stage: "remove-stale", bytes: totalBytes))
                    }
                    preRemovedBytes += target.stagedBytes
                } else {
                    stagedToDelete.append((target.stagedPath, target.stagedBytes))
                    continue
                }
            }
            if target.activeBytes > 0 {
                guard cloud.stageRename(target.path, target.stagedPath) else {
                    return ClonedFilesOutcome(verdict: .failed(stage: "rename", bytes: totalBytes))
                }
                stagedToDelete.append((target.stagedPath, target.activeBytes))
                needsBirdRestart = true
            }
        }

        var birdRestarted = false
        if needsBirdRestart {
            guard shouldContinue(), cloud.restartBird() else {
                let stagedBytes = stagedToDelete.reduce(Int64(0)) { $0 + $1.bytes }
                return ClonedFilesOutcome(verdict: .failed(stage: "restart-bird", bytes: stagedBytes))
            }
            birdRestarted = true

            var idleConfirmed = false
            for _ in 0..<max(1, maxIdleChecks) {
                guard shouldContinue() else { break }
                cloud.settleRestart()
                if let afterStatus = cloud.syncStatus(), afterStatus.isIdle {
                    idleConfirmed = true
                    break
                }
            }
            guard idleConfirmed else {
                let stagedBytes = stagedToDelete.reduce(Int64(0)) { $0 + $1.bytes }
                return ClonedFilesOutcome(
                    verdict: .abortedNotIdleAfterRestart(stagedBytes: stagedBytes),
                    birdRestarted: true
                )
            }
        }

        var removedBytes = preRemovedBytes
        for item in stagedToDelete {
            guard shouldContinue() else {
                return ClonedFilesOutcome(
                    verdict: .failed(stage: "cancelled", bytes: totalBytes),
                    birdRestarted: birdRestarted
                )
            }
            guard cloud.removeDirectory(item.path) else {
                return ClonedFilesOutcome(
                    verdict: .failed(stage: "delete", bytes: item.bytes),
                    birdRestarted: birdRestarted
                )
            }
            removedBytes += item.bytes
        }

        let freeAfter = cloud.realFreeBytes()
        let snapshots = cloud.localSnapshots()
        return ClonedFilesOutcome(
            verdict: .cleaned(
                removedBytes: removedBytes,
                realFreeBefore: freeBefore,
                realFreeAfter: freeAfter,
                localSnapshots: snapshots
            ),
            birdRestarted: birdRestarted
        )
    }
}

// MARK: - Reporting

/// What one scan observed about iCloud Drive's footprint on this Mac.
///
/// `localBytes == evictableBytes + heldBytes` once upload state is known:
/// every materialized item is either removable right now or held for a
/// reason this struct names.
struct DriveStats: Codable, Equatable, Sendable {
    var localBytes: Int64 = 0
    var localFileCount = 0
    var evictableBytes: Int64 = 0
    var evictableFileCount = 0
    var heldBytes: Int64 = 0
    var heldFileCount = 0
    var holds: [HoldShare] = []
    var folders: [FolderUsage] = []
    var scannedAt: Date?
    /// The census is stat-only, so local bytes are always known. Upload state
    /// is known only after a removal pass has asked iCloud.
    var uploadStateKnown = false

    init() {}

    /// Folds the index and the holds into the numbers the UI shows.
    init(entries: [String: IndexEntry], holds: [String: Hold], uploadStateKnown: Bool, scannedAt: Date?, folderLimit: Int = 12, root: String) {
        var folderBytes: [String: Int64] = [:]
        var byReason: [HoldReason: [(name: String, bytes: Int64)]] = [:]
        var errors: [String: Int] = [:]
        for (path, entry) in entries {
            localBytes += entry.bytes
            localFileCount += 1
            if let hold = holds[path] {
                heldBytes += entry.bytes
                heldFileCount += 1
                byReason[hold.reason, default: []].append(((path as NSString).lastPathComponent, entry.bytes))
                if let error = hold.uploadError { errors[error, default: 0] += 1 }
            } else if uploadStateKnown {
                evictableBytes += entry.bytes
                evictableFileCount += 1
            }
            let parts = path.dropFirst(root.count).split(separator: "/")
            if parts.count > 1 { folderBytes[String(parts[0]), default: 0] += entry.bytes }
        }
        self.uploadStateKnown = uploadStateKnown
        self.scannedAt = scannedAt
        let uploadError = errors.max { $0.value < $1.value }?.key
        self.holds = byReason.map { reason, files in
            HoldShare(
                reason: reason,
                count: files.count,
                bytes: files.reduce(0) { $0 + $1.bytes },
                examples: files.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }.prefix(3).map(\.name),
                uploadError: reason == .uploadFailed ? uploadError : nil)
        }.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.count > $1.count }
        self.folders = folderBytes.sorted { $0.value > $1.value }
            .prefix(folderLimit).map { FolderUsage(name: $0.key, bytes: $0.value) }
    }

    var localFolderNames: [String] { folders.map(\.name) }

    /// Why space is not being freed, when the held share dominates.
    var blockedExplanation: String? {
        guard heldFileCount > 0, heldBytes > evictableBytes, let largest = holds.first else { return nil }
        let share = "\(ByteText.string(largest.bytes)) of the held space"
        switch largest.reason {
        case .notUploaded, .uploading:
            return "iCloud hasn't finished uploading the files behind \(share). Until it does, removing the local copy would delete the only copy."
        case .uploadFailed:
            let said = largest.uploadError.map { " It reports: \u{201C}\($0)\u{201D}" } ?? ""
            return "iCloud tried to upload the files behind \(share) and failed.\(said) They stay on this Mac until the upload succeeds; iCloud retries on its own."
        case .conflicted:
            return "The files behind \(share) have unresolved sync conflicts. Resolve them in Finder first."
        case .inUse:
            return "Another app has the files behind \(share) open. Close it and run this again."
        case .keptLocal:
            return "iCloud keeps the items behind \(share) on this Mac by design (Finder aliases and similar). They can't be removed."
        case .packageMember:
            return "The files behind \(share) live inside a package (an .xcodeproj, .app or similar). macOS only removes a package as a whole, and it didn't release this one."
        case .notEvictable:
            return "iCloud didn't act on the request for the files behind \(share) and gave no reason."
        }
    }
}

/// One hold reason with its share of the held space, largest first in
/// `DriveStats.holds`. Three unrelated things can block a run at once; one
/// label for all of them hid that.
struct HoldShare: Codable, Equatable, Sendable, Identifiable {
    var id: HoldReason { reason }
    var reason: HoldReason
    var count: Int
    var bytes: Int64
    /// Up to three file names, largest first.
    var examples: [String] = []
    var uploadError: String?
}

struct FolderUsage: Codable, Equatable, Sendable, Identifiable {
    var id: String { name }
    let name: String
    let bytes: Int64
}

/// The measured result of one removal pass. Every number is observed after
/// the fact: a request that returned without complaint contributes nothing.
struct SweepOutcome: Equatable, Sendable {
    enum Trigger: String, Equatable, Sendable {
        /// Census only; nothing is removed.
        case automatic
        /// The button: removal pass, then the queue, then orphaned upload cache.
        case manual
        case headless
        /// The queue alone; local copies stay.
        case cancelQueue
        /// Orphaned bird `ClonedFiles` cache alone; local Drive copies stay.
        case cleanCache
        /// iCloud downloaded something on its own and the watchdog is on:
        /// removal pass, then the queue, nobody pressed anything.
        case watchdog

        /// Whether the per-file removal pipeline runs.
        var removesFiles: Bool { self != .automatic && self != .cancelQueue && self != .cleanCache }
    }

    var trigger: Trigger = .automatic
    var freedBytes: Int64 = 0
    var evictedCount = 0
    var brctlFallbackCount = 0
    var stats = DriveStats()
    /// nil for a census.
    var queue: QueueOutcome?
    /// nil when orphaned `ClonedFiles` cleanup was not run.
    var clonedFiles: ClonedFilesOutcome?
    /// nil when automatic video deduplication was not run.
    var dedupe: DedupeOutcome?

    init(
        trigger: Trigger = .automatic,
        freedBytes: Int64 = 0,
        evictedCount: Int = 0,
        brctlFallbackCount: Int = 0,
        stats: DriveStats = DriveStats(),
        queue: QueueOutcome? = nil,
        clonedFiles: ClonedFilesOutcome? = nil,
        dedupe: DedupeOutcome? = nil
    ) {
        self.trigger = trigger
        self.freedBytes = freedBytes
        self.evictedCount = evictedCount
        self.brctlFallbackCount = brctlFallbackCount
        self.stats = stats
        self.queue = queue
        self.clonedFiles = clonedFiles
        self.dedupe = dedupe
    }

    init(
        trigger: Trigger,
        results: [ItemResult],
        stats: DriveStats,
        queue: QueueOutcome? = nil,
        clonedFiles: ClonedFilesOutcome? = nil,
        dedupe: DedupeOutcome? = nil
    ) {
        self.trigger = trigger
        self.stats = stats
        self.queue = queue
        self.clonedFiles = clonedFiles
        self.dedupe = dedupe
        for case .evicted(_, let freed, let viaBrctl) in results {
            freedBytes += freed
            evictedCount += 1
            if viaBrctl { brctlFallbackCount += 1 }
        }
    }

    var summary: String { summary(hidingNames: false) }

    /// One sentence per hold reason, so a run blocked for three different
    /// reasons says so, then the queue's own sentence and any upload-cache action.
    func summary(hidingNames: Bool) -> String {
        if trigger == .cleanCache {
            return clonedFiles?.summary ?? ""
        }
        var parts: [String] = []
        if trigger.removesFiles {
            parts.append(evictedCount > 0
                ? "Freed \(ByteText.string(freedBytes)) from \(Self.fileText(evictedCount))."
                : "No space was freed.")
            for share in stats.holds {
                var sentence = "\(ByteText.string(share.bytes)) \(Self.acrossText(share.count)) can't be removed yet: \(share.reason.summary)"
                if let said = share.uploadError {
                    sentence += " (\(said))"
                } else if share.reason.namesAreUseful, !hidingNames, !share.examples.isEmpty {
                    let names = share.examples.joined(separator: ", ")
                    sentence += share.count > share.examples.count ? " (\(names), …)" : " (\(names))"
                }
                parts.append(sentence + ".")
            }
        }
        if let queue { parts.append(queue.summary) }
        if let dedupe, dedupe.trashedCount > 0 { parts.append(dedupe.summary) }
        if let cacheNote = clonedFiles?.detailForSweepSummary { parts.append(cacheNote) }
        return parts.joined(separator: " ")
    }

    static func fileText(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count.formatted()) files"
    }

    static func acrossText(_ count: Int) -> String {
        count == 1 ? "in 1 file" : "across \(count.formatted()) files"
    }
}

/// Byte formatting usable from any isolation domain. `ByteCountFormatter`
/// is not thread-safe, so one is built per call.
enum ByteText {
    static func string(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: bytes)
    }
}
