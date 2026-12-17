import Darwin
import FileProvider
import Foundation

/// iCloud's answer to one eviction request, as a value.
///
/// This is the only place a thrown error is turned into data. Everything
/// downstream pattern-matches on it; nothing else in the app catches.
enum EvictionReply: Equatable, Sendable {
    case accepted
    /// NSFileProviderError -2008 / -2009: the item is not safe to remove yet,
    /// or never will be. `ItemState` says which.
    case refused
    /// NSPOSIXErrorDomain EBUSY: APFS could not purge because the file is open.
    case busy
    /// NSCocoaErrorDomain 4 "doesn't exist": the provider does not know the
    /// item on its own (files inside packages, stale metadata). bird's own
    /// tool still evicts such files.
    case unknownItem
    case failed(domain: String, code: Int)

    init(_ error: any Error) {
        let chain = sequence(first: error as NSError) { $0.userInfo[NSUnderlyingErrorKey] as? NSError }
            .prefix(8)
        let known: [EvictionReply] = chain.compactMap { e in
            switch (e.domain, e.code) {
            case (NSFileProviderError.errorDomain, NSFileProviderError.nonEvictable.rawValue),
                 (NSFileProviderError.errorDomain, NSFileProviderError.nonEvictableChildren.rawValue):
                .refused
            case (NSPOSIXErrorDomain, Int(EBUSY)):
                .busy
            case (NSCocoaErrorDomain, NSFileNoSuchFileError):
                .unknownItem
            default:
                nil
            }
        }
        let top = error as NSError
        self = known.first ?? .failed(domain: top.domain, code: top.code)
    }
}

/// What iCloud says about one item. Read after a refusal only: each read is
/// an XPC round trip to fileproviderd, which is why the census never asks.
struct ItemState: Equatable, Sendable {
    var hasConflict = false
    var isUploading = false
    var isUploaded = false
    var isAlias = false
    var uploadError: String?
}

/// Active upload + download queues parsed in one pass from `fileproviderctl dump`.
struct SyncActivity: Equatable, Sendable {
    var download: DownloadQueue = .empty
    var upload: DownloadQueue = .empty

    static let idle = SyncActivity()
}

/// What fileproviderd reports as queued for transfer across iCloud Drive:
/// the number behind Finder's "Downloading/Uploading N items" popover.
///
/// bird fills downloads on its own ("speculative content policy") and, on Tahoe
/// 26.4 and later, whenever Finder merely shows a folder. Per-file eviction
/// of a queued item does not remove it from the queue; eviction of the
/// enclosing directories does.
struct DownloadQueue: Equatable, Sendable {
    var completedBytes: Int64 = 0
    var totalBytes: Int64 = 0

    var pendingBytes: Int64 { max(0, totalBytes - completedBytes) }
    var isEmpty: Bool { pendingBytes == 0 }
    var fractionCompleted: Double {
        totalBytes > 0 ? min(1, max(0, Double(completedBytes) / Double(totalBytes))) : 0
    }

    static let empty = DownloadQueue()

    /// The `download progress:` line of `fileproviderctl dump`. With nothing
    /// queued the line carries no "Completed" fragment at all.
    static func parse(line: Substring) -> DownloadQueue? {
        parseProgress(line: line, marker: "download progress:")
    }

    /// The `upload progress:` line of `fileproviderctl dump`.
    static func parseUpload(line: Substring) -> DownloadQueue? {
        parseProgress(line: line, marker: "upload progress:")
    }

    private static func parseProgress(line: Substring, marker: String) -> DownloadQueue? {
        guard line.contains(marker) else { return nil }
        guard let range = line.range(of: "Completed: ") else { return .empty }
        let numbers = line[range.upperBound...]
            .split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard numbers.count >= 3, numbers[1] == "of",
              let completed = Int64(numbers[0]), let total = Int64(numbers[2]) else { return .empty }
        return DownloadQueue(completedBytes: completed, totalBytes: total)
    }

    /// Scans `fileproviderctl dump` lines while scoping progress lines
    /// to `com.apple.CloudDocs.iCloudDriveFileProvider` when multiple providers
    /// appear in the dump.
    struct DumpParser {
        private var expectingProviderName = false
        private var seenAnyProvider = false
        private var inCloudDocs = false
        private(set) var upload: DownloadQueue?

        mutating func feed(_ line: Substring) -> DownloadQueue? {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("===="), trimmed.allSatisfy({ $0 == "=" }) {
                expectingProviderName.toggle()
                return nil
            }
            if expectingProviderName, !trimmed.isEmpty {
                seenAnyProvider = true
                inCloudDocs = trimmed == "com.apple.CloudDocs.iCloudDriveFileProvider"
                return nil
            }
            guard inCloudDocs || !seenAnyProvider else { return nil }
            if let up = DownloadQueue.parseUpload(line: line) {
                upload = up
                return nil
            }
            return DownloadQueue.parse(line: line)
        }
    }
}

/// What `brctl status` reports across all CloudKit / iCloud containers.
///
/// macOS 27 embeds ANSI SGR color escapes and emits `blocked-app-uninstalled`
/// and `needs-sync|blocked-app-uninstalled` (with `sync:idle`) for uninstalled
/// apps alongside `>>> SYNC DISABLED (app not installed)`. Only enabled
/// containers with active client/sync state or unclean item lines block cleanup.
struct SyncStatus: Equatable, Sendable {
    struct ActiveContainer: Equatable, Sendable {
        var name: String
        var clientState: String
        var syncState: String
    }

    var totalContainers = 0
    var disabledContainers = 0
    var activeContainers: [ActiveContainer] = []
    /// Unexpected unclean item or diagnostic lines outside benign headers/notices.
    var activeItemLines = 0

    /// True only when at least one container was parsed and nothing is in flight.
    var isIdle: Bool {
        totalContainers > 0 && activeContainers.isEmpty && activeItemLines == 0
    }

    static let idle = SyncStatus(totalContainers: 1)

    /// Strips ANSI CSI escape sequences (such as `\u{1B}[0;1;30m` and `\u{1B}[0m`).
    static func stripANSI(_ text: String) -> String {
        guard text.contains("\u{1B}") else { return text }
        var out = String()
        out.reserveCapacity(text.utf8.count)
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "\u{1B}" {
                let next = text.index(after: index)
                if next < text.endIndex, text[next] == "[" {
                    var scan = text.index(after: next)
                    while scan < text.endIndex {
                        let scalar = text[scan].unicodeScalars.first?.value ?? 0
                        scan = text.index(after: scan)
                        if (0x40...0x7E).contains(scalar) { break }
                    }
                    index = scan
                    continue
                }
            }
            out.append(text[index])
            index = text.index(after: index)
        }
        return out
    }

    /// Parses raw stdout of `brctl status`. Returns nil when no container lines
    /// were recognized (fail-closed so cleanup never runs on unparsed output).
    static func parse(_ rawOutput: String) -> SyncStatus? {
        var status = SyncStatus()
        for rawLine in rawOutput.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let clean = stripANSI(String(rawLine))
            let trimmed = clean.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if isHeaderLine(trimmed)
                || trimmed.hasPrefix("Desktop & Documents:")
                || trimmed.hasPrefix(">>> SYNC DISABLED") {
                continue
            }
            if trimmed.hasPrefix("<"), trimmed.hasSuffix(">"), let metaStart = trimmed.range(of: " {") {
                status.totalContainers += 1
                let header = trimmed[trimmed.index(after: trimmed.startIndex)..<metaStart.lowerBound]
                let name = String(header.split(separator: " ", maxSplits: 1).first ?? "")
                let metadata = trimmed[metaStart.upperBound..<trimmed.index(before: trimmed.endIndex)]
                let clientState = field("client:", in: metadata) ?? ""
                let syncState = field("sync:", in: metadata) ?? ""
                let clientFlags = Set(clientState.split(separator: "|").map(String.init))
                let syncFlags = Set(syncState.split(separator: "|").map(String.init))

                let idleSyncFlags: Set<String> = ["idle", "oob-sync-ack", "has-synced-down"]
                if clientFlags.contains("blocked-app-uninstalled"),
                   syncFlags.isEmpty || syncFlags.isSubset(of: idleSyncFlags) {
                    status.disabledContainers += 1
                    continue
                }
                let clientIdle = clientFlags == ["idle"]
                let syncIdle = !syncFlags.isEmpty && syncFlags.isSubset(of: idleSyncFlags)
                if clientIdle && syncIdle {
                    continue
                }
                status.activeContainers.append(ActiveContainer(
                    name: name,
                    clientState: clientState,
                    syncState: syncState
                ))
            } else {
                status.activeItemLines += 1
            }
        }
        return status.totalContainers > 0 ? status : nil
    }

    private static func isHeaderLine(_ line: String) -> Bool {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count >= 3, Int(parts[0]) != nil else { return false }
        return parts[1].hasPrefix("container") && parts[2].hasPrefix("matching")
    }

    private static func field(_ prefix: String, in metadata: Substring) -> String? {
        for token in metadata.split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
            if token.hasPrefix(prefix) {
                return String(token.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: "}")))
            }
        }
        return nil
    }
}

/// One bird MMCS `ClonedFiles` cache location (and any leftover `.old` staging directory).
struct ClonedFilesTarget: Equatable, Sendable {
    var path: String
    var stagedPath: String
    var activeBytes: Int64
    var stagedBytes: Int64

    var totalBytes: Int64 { activeBytes + stagedBytes }
}

/// Direct `lstat`-only probe of `~/Library/Caches/CloudKit/com.apple.bird/*/MMCS/ClonedFiles`.
///
/// Never follows symlinks, never traverses third-party iCloud app containers,
/// and never talks to FileProvider.
enum ClonedFilesScanner {
    static let activeDirectoryName = "ClonedFiles"
    static let stagedDirectoryName = "ClonedFiles.old"

    static var defaultBirdCacheRoot: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/CloudKit/com.apple.bird", isDirectory: true)
            .path
    }

    struct ScanResult: Equatable, Sendable {
        var targets: [ClonedFilesTarget] = []
        /// True when macOS TCC denied reading `~/Library/Caches/CloudKit/com.apple.bird`
        /// (requires Full Disk Access for GUI apps).
        var accessDenied = false
    }

    static func scan(birdCacheRoot: String = defaultBirdCacheRoot) -> [ClonedFilesTarget] {
        scanDetailed(birdCacheRoot: birdCacheRoot).targets
    }

    static func scanDetailed(birdCacheRoot: String = defaultBirdCacheRoot) -> ScanResult {
        guard let handle = opendir(birdCacheRoot) else {
            let denied = errno == EPERM || errno == EACCES
            return ScanResult(targets: [], accessDenied: denied)
        }
        defer { closedir(handle) }

        var targets: [ClonedFilesTarget] = []
        while let entry = readdir(handle) {
            let name = entryName(entry)
            if name.isEmpty || name == "." || name == ".." || name.hasPrefix(".") || name == "Packages" {
                continue
            }
            let accountDir = birdCacheRoot + "/" + name
            guard isRealDirectory(accountDir) else { continue }
            let mmcsDir = accountDir + "/MMCS"
            guard isRealDirectory(mmcsDir) else { continue }

            let activePath = mmcsDir + "/" + activeDirectoryName
            let stagedPath = mmcsDir + "/" + stagedDirectoryName
            let activeBytes = isRealDirectory(activePath) ? directoryAllocatedBytes(activePath) : 0
            let stagedBytes = isRealDirectory(stagedPath) ? directoryAllocatedBytes(stagedPath) : 0
            if activeBytes > 0 || stagedBytes > 0 {
                targets.append(ClonedFilesTarget(
                    path: activePath,
                    stagedPath: stagedPath,
                    activeBytes: activeBytes,
                    stagedBytes: stagedBytes
                ))
            }
        }
        return ScanResult(targets: targets.sorted { $0.path < $1.path }, accessDenied: false)
    }

    /// Sums `st_blocks * 512` inside a single cache directory without following symlinks.
    static func directoryAllocatedBytes(_ root: String) -> Int64 {
        var total: Int64 = 0
        var stack: [String] = [root]
        while let dir = stack.popLast() {
            guard let handle = opendir(dir) else { continue }
            defer { closedir(handle) }
            while let entry = readdir(handle) {
                let name = entryName(entry)
                if name.isEmpty || name == "." || name == ".." { continue }
                let path = dir + "/" + name
                var info = stat()
                guard lstat(path, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    stack.append(path)
                case S_IFREG:
                    total += Int64(info.st_blocks) * 512
                default:
                    break
                }
            }
        }
        return total
    }

    private static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func entryName(_ entry: UnsafeMutablePointer<dirent>) -> String {
        withUnsafeBytes(of: entry.pointee.d_name) { raw -> String in
            guard let base = raw.baseAddress else { return "" }
            return String(cString: base.assumingMemoryBound(to: CChar.self))
        }
    }
}

/// Parses `tmutil listlocalsnapshots /` output into snapshot identifiers.
enum LocalSnapshots {
    static func parse(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  !line.hasPrefix("Snapshots for "),
                  !line.hasSuffix(":") else { return nil }
            return line
        }
    }
}

/// The effect boundary. Every interaction with iCloud, the file system or the
/// clock goes through one of these closures, so the sweep itself is a pure
/// function of what they return and can be exercised against a fake.
struct Cloud: Sendable {
    var evict: @Sendable (URL) -> EvictionReply
    var evictWithBrctl: @Sendable (URL) -> Bool
    /// nil when the item cannot be read at all.
    var state: @Sendable (URL) -> ItemState?
    /// Bytes allocated on disk right now; 0 for a dataless placeholder or a
    /// file that is gone.
    var localBytes: @Sendable (String) -> Int64
    var isPackage: @Sendable (String) -> Bool
    /// Gives bird a moment between observations.
    var settle: @Sendable () -> Void
    /// fileproviderd's download queue; nil when it could not be read in time.
    var pendingQueue: @Sendable () -> DownloadQueue?
    /// Combined upload + download progress from one `fileproviderctl dump -l` read.
    /// Defaults to wrapping `pendingQueue` with an empty upload queue so fakes only
    /// need to supply `pendingQueue` unless testing upload progress.
    var syncActivity: (@Sendable () -> SyncActivity?)? = nil
    /// `brctl evict` on a directory. The only known way to pull queued
    /// downloads back out of the queue. Never for packages or their members.
    var evictDirectory: @Sendable (URL) -> Bool
    /// Visible, non-hidden child directories, full paths, sorted.
    var subdirectories: @Sendable (String) -> [String]
    /// Closes Finder windows showing iCloud Drive, which would otherwise
    /// re-queue the folder on Tahoe. Returns how many closed, nil when Finder
    /// could not be asked (Automation permission refused, or no reply).
    var closeFinderWindowsOnDrive: @Sendable () -> Int?
    /// Parsed `brctl status` across all containers; nil when unreadable or timed out.
    var syncStatus: @Sendable () -> SyncStatus? = { nil }
    /// Direct `lstat` scan of bird's `MMCS/ClonedFiles` (+ leftover `.old`) directories.
    var clonedFilesTargets: @Sendable () -> [ClonedFilesTarget] = { [] }
    /// Detailed scan including macOS TCC permission status for `bird` cache.
    var clonedFilesScan: (@Sendable () -> ClonedFilesScanner.ScanResult)? = nil
    /// Atomically renames `ClonedFiles` to `ClonedFiles.old`.
    var stageRename: @Sendable (String, String) -> Bool = { _, _ in false }
    /// Removes a staged `ClonedFiles.old` directory.
    var removeDirectory: @Sendable (String) -> Bool = { _ in false }
    /// Restarts `bird` cleanly (bounded subprocess).
    var restartBird: @Sendable () -> Bool = { false }
    /// Real free bytes on the data volume (`statfs`), matching `df`.
    var realFreeBytes: @Sendable () -> Int64 = { 0 }
    /// Local APFS snapshots on `/` that may pin freed blocks.
    var localSnapshots: @Sendable () -> [String] = { [] }
    /// Short bounded pause between post-restart `brctl status` checks.
    var settleRestart: @Sendable () -> Void = {}
}

extension Cloud {
    static let live = Cloud(
        evict: { url in
            do {
                try FileManager.default.evictUbiquitousItem(at: url)
                return .accepted
            } catch {
                return EvictionReply(error)
            }
        },
        evictWithBrctl: { url in
            // Exit 0 on success, 1 on refusal. On a file inside a package it
            // dies with an uncaught exception (exit 134); the sweep never
            // sends it one. Whatever it says, only an observed drop counts.
            Tool.run("/usr/bin/brctl", ["evict", url.path], timeout: 60) == .exited(0)
        },
        state: { url in
            var url = url
            url.removeAllCachedResourceValues()
            guard let v = try? url.resourceValues(forKeys: [
                .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemIsUploadingKey,
                .ubiquitousItemIsUploadedKey, .ubiquitousItemUploadingErrorKey, .isAliasFileKey,
            ]) else { return nil }
            return ItemState(
                hasConflict: v.ubiquitousItemHasUnresolvedConflicts ?? false,
                isUploading: v.ubiquitousItemIsUploading ?? false,
                isUploaded: v.ubiquitousItemIsUploaded ?? false,
                isAlias: v.isAliasFile ?? false,
                uploadError: v.ubiquitousItemUploadingError?.localizedDescription)
        },
        localBytes: { path in DriveScanner.entry(at: path)?.bytes ?? 0 },
        isPackage: { dir in
            (try? URL(fileURLWithPath: dir, isDirectory: true)
                .resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false
        },
        settle: { Thread.sleep(forTimeInterval: 0.3) },
        pendingQueue: {
            Cloud.readLiveSyncActivity()?.download
        },
        syncActivity: {
            Cloud.readLiveSyncActivity()
        },
        evictDirectory: { url in
            Tool.run("/usr/bin/brctl", ["evict", url.path], timeout: 120) == .exited(0)
        },
        subdirectories: { dir in
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
            return names.filter { !$0.hasPrefix(".") }.sorted().compactMap { name in
                let path = dir + "/" + name
                var info = stat()
                guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
                return path
            }
        },
        closeFinderWindowsOnDrive: {
            let script = """
            tell application "Finder"
                set closed to 0
                set wins to (get every Finder window)
                repeat with i from (count of wins) to 1 by -1
                    set w to item i of wins
                    try
                        set isDrive to false
                        try
                            if (POSIX path of (target of w as alias)) contains "/Library/Mobile Documents/" then set isDrive to true
                        on error
                            if (URL of target of w) contains "/Library/Mobile%20Documents/" then set isDrive to true
                        end try
                        if isDrive then
                            close w
                            set closed to closed + 1
                        end if
                    end try
                end repeat
                return closed
            end tell
            """
            var reply = ""
            let run = Tool.run("/usr/bin/osascript", ["-e", script], timeout: 20) { line in
                reply = String(line)
                return false
            }
            guard run == .exited(0) else { return nil }
            return Int(reply.trimmingCharacters(in: .whitespacesAndNewlines))
        },
        syncStatus: {
            var output = ""
            let run = Tool.run("/usr/bin/brctl", ["status"], timeout: 25) { line in
                output += line
                output += "\n"
                return false
            }
            guard run == .exited(0) else { return nil }
            return SyncStatus.parse(output)
        },
        clonedFilesTargets: {
            ClonedFilesScanner.scan()
        },
        clonedFilesScan: {
            ClonedFilesScanner.scanDetailed()
        },
        stageRename: { from, to in
            guard (from as NSString).lastPathComponent == ClonedFilesScanner.activeDirectoryName,
                  (to as NSString).lastPathComponent == ClonedFilesScanner.stagedDirectoryName else {
                return false
            }
            return rename(from, to) == 0
        },
        removeDirectory: { path in
            guard (path as NSString).lastPathComponent == ClonedFilesScanner.stagedDirectoryName else {
                return false
            }
            return (try? FileManager.default.removeItem(atPath: path)) != nil
        },
        restartBird: {
            // `pkill -x bird` exits 0 when signaled, 1 when no `bird` process was running.
            switch Tool.run("/usr/bin/pkill", ["-x", "bird"], timeout: 10) {
            case .exited(0), .exited(1): return true
            default: return false
            }
        },
        realFreeBytes: {
            StorageGauge.readStatfs("/System/Volumes/Data")?.free
                ?? StorageGauge.readStatfs("/")?.free
                ?? 0
        },
        localSnapshots: {
            var output = ""
            let run = Tool.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"], timeout: 10) { line in
                output += line
                output += "\n"
                return false
            }
            guard run == .exited(0) else { return [] }
            return LocalSnapshots.parse(output)
        },
        settleRestart: { Thread.sleep(forTimeInterval: 1.5) }
    )

    /// Reads both `upload progress:` and `download progress:` from one
    /// short-circuited `fileproviderctl dump -l` invocation (~0.6 s).
    private static func readLiveSyncActivity() -> SyncActivity? {
        var download: DownloadQueue?
        var parser = DownloadQueue.DumpParser()
        let run = Tool.run(
            "/usr/bin/fileproviderctl",
            ["dump", "-l", "com.apple.CloudDocs.iCloudDriveFileProvider"],
            timeout: 15
        ) { line in
            guard let queue = parser.feed(line) else { return false }
            download = queue
            return true
        }
        switch run {
        case .stoppedEarly, .exited:
            guard let download else { return nil }
            return SyncActivity(download: download, upload: parser.upload ?? .empty)
        case .timedOut, .failedToLaunch:
            return nil
        }
    }

    func readSyncActivity() -> SyncActivity? {
        if let syncActivity { return syncActivity() }
        guard let download = pendingQueue() else { return nil }
        return SyncActivity(download: download, upload: .empty)
    }

    func scanClonedFiles() -> ClonedFilesScanner.ScanResult {
        if let clonedFilesScan { return clonedFilesScan() }
        return ClonedFilesScanner.ScanResult(targets: clonedFilesTargets(), accessDenied: false)
    }
}

/// A command line tool run with a deadline. Each stdout line is offered to
/// `consume`; returning true stops the tool right there.
enum Tool {
    enum Result: Equatable {
        case exited(Int32)
        case stoppedEarly
        case timedOut
        case failedToLaunch
    }

    static func run(
        _ executable: String, _ arguments: [String], timeout: TimeInterval,
        consume: ((Substring) -> Bool)? = nil
    ) -> Result {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return .failedToLaunch }

        let state = RunState()
        let deadline = DispatchWorkItem {
            state.mark(.timedOut)
            state.scheduleStop(task)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)

        // Read directly via POSIX read(2) to avoid ObjC NSData autorelease
        // accumulation on GCD threads. On early stop, close the pipe before
        // signaling so a noisy child gets EPIPE/SIGPIPE instead of pumping
        // tens of megabytes into memory while terminating.
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var buffer: [UInt8] = []
        var stoppedEarly = false

        readLoop: while true {
            let n = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            guard let consume else { continue }
            buffer.append(contentsOf: chunk[..<n])
            var lineStart = 0
            while let rel = buffer[lineStart...].firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: buffer[lineStart..<rel], as: UTF8.self)
                lineStart = rel + 1
                if consume(Substring(line)) {
                    stoppedEarly = true
                    state.mark(.stoppedEarly)
                    try? reader.close()
                    state.scheduleStop(task)
                    break readLoop
                }
            }
            if lineStart > 0 {
                if lineStart == buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                } else {
                    buffer.removeFirst(lineStart)
                }
            }
        }
        if !stoppedEarly, let consume, !buffer.isEmpty {
            let tail = String(decoding: buffer, as: UTF8.self)
            if consume(Substring(tail)) {
                state.mark(.stoppedEarly)
            }
        }
        try? reader.close()
        task.waitUntilExit()
        deadline.cancel()
        state.cancelKill()
        return state.value ?? .exited(task.terminationStatus)
    }

    private final class RunState: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Result?
        private var killItem: DispatchWorkItem?
        var value: Result? { lock.withLock { _value } }
        /// First mark wins: a stop we asked for is not a timeout.
        func mark(_ result: Result) { lock.withLock { if _value == nil { _value = result } } }

        /// SIGTERM, and SIGKILL two seconds later for a tool that ignores it.
        func scheduleStop(_ task: Process) {
            task.terminate()
            let pid = task.processIdentifier
            guard pid > 0 else { return }
            let item = DispatchWorkItem {
                if task.isRunning { kill(pid, SIGKILL) }
            }
            lock.withLock {
                killItem?.cancel()
                killItem = item
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2, execute: item)
        }

        func cancelKill() {
            lock.withLock {
                killItem?.cancel()
                killItem = nil
            }
        }
    }
}
