import Darwin
import Foundation

/// Real disk capacity, CacheDelete purgeable headroom, orphaned bird upload
/// cache, local APFS snapshots, and iCloud quota.
struct StorageGauge: Equatable, Sendable {
    /// Startup / Data volume capacity (`statfs`), in bytes.
    var diskTotal: Int64
    /// Real free space (`statfs` `f_bavail * f_bsize`), matching `df -H /` and
    /// `volumeAvailableCapacityKey`. Never inflated by CacheDelete purgeable.
    var diskFree: Int64
    /// CacheDelete purgeable headroom (`max(0, importantUsage - diskFree)`),
    /// clamped to `diskTotal - diskFree`.
    var diskPurgeable: Int64
    /// Allocated bytes in `~/Library/Caches/CloudKit/com.apple.bird/*/MMCS/ClonedFiles`
    /// (plus any leftover `ClonedFiles.old`), measured via `lstat` `st_blocks`.
    var clonedFilesBytes: Int64
    /// True when macOS TCC denied reading `bird`'s cache directory (Full Disk Access needed).
    var clonedFilesAccessDenied: Bool
    /// Local APFS snapshots on `/` that may pin freed blocks.
    var localSnapshots: [String]
    /// iCloud quota still unused, as reported by bird (`brctl quota`). The plan
    /// size is not exposed by any public API, so only the remainder is shown.
    var iCloudAvailable: Int64?

    /// Real free plus purgeable (important-usage capacity), clamped to `diskTotal`.
    var diskAvailable: Int64 { min(diskTotal, diskFree + diskPurgeable) }
    /// Used space based on real free blocks, ignoring purgeable cache.
    var diskUsed: Int64 { max(0, diskTotal - diskFree) }
    var diskUsedFraction: Double {
        diskTotal > 0 ? min(1, max(0, Double(diskUsed) / Double(diskTotal))) : 0
    }

    init(
        diskTotal: Int64 = 0,
        diskFree: Int64 = 0,
        diskPurgeable: Int64 = 0,
        clonedFilesBytes: Int64 = 0,
        clonedFilesAccessDenied: Bool = false,
        localSnapshots: [String] = [],
        iCloudAvailable: Int64? = nil
    ) {
        let clampedTotal = max(0, diskTotal)
        let clampedFree = min(max(0, diskFree), clampedTotal)
        let clampedPurgeable = min(max(0, diskPurgeable), clampedTotal - clampedFree)
        self.diskTotal = clampedTotal
        self.diskFree = clampedFree
        self.diskPurgeable = clampedPurgeable
        self.clonedFilesBytes = max(0, clonedFilesBytes)
        self.clonedFilesAccessDenied = clonedFilesAccessDenied
        self.localSnapshots = localSnapshots
        self.iCloudAvailable = iCloudAvailable
    }

    /// Pure derivation from raw OS volume readings.
    static func volume(
        totalBytes: Int64,
        freeBytes: Int64,
        importantUsageBytes: Int64?,
        clonedFilesBytes: Int64 = 0,
        clonedFilesAccessDenied: Bool = false,
        localSnapshots: [String] = [],
        iCloudAvailable: Int64? = nil
    ) -> StorageGauge {
        let clampedTotal = max(0, totalBytes)
        let clampedFree = min(max(0, freeBytes), clampedTotal)
        let clampedImportant = importantUsageBytes.map { min(max(0, $0), clampedTotal) } ?? clampedFree
        let purgeable = clampedImportant > clampedFree ? clampedImportant - clampedFree : 0
        return StorageGauge(
            diskTotal: clampedTotal,
            diskFree: clampedFree,
            diskPurgeable: purgeable,
            clonedFilesBytes: clonedFilesBytes,
            clonedFilesAccessDenied: clonedFilesAccessDenied,
            localSnapshots: localSnapshots,
            iCloudAvailable: iCloudAvailable
        )
    }

    static func read(volumePath: String = "/System/Volumes/Data", cloud: Cloud = .live) -> StorageGauge {
        let (total, free) = readStatfs(volumePath) ?? readStatfs("/") ?? (0, 0)
        let important = readImportantUsage(volumePath) ?? readImportantUsage("/")
        let scan = cloud.scanClonedFiles()
        let clonedBytes = scan.targets.reduce(Int64(0)) { $0 + $1.totalBytes }
        let snapshots = cloud.localSnapshots()
        let quota = readICloudQuota()
        return volume(
            totalBytes: total,
            freeBytes: free,
            importantUsageBytes: important,
            clonedFilesBytes: clonedBytes,
            clonedFilesAccessDenied: scan.accessDenied,
            localSnapshots: snapshots,
            iCloudAvailable: quota
        )
    }

    static func readStatfs(_ path: String) -> (total: Int64, free: Int64)? {
        var stats = statfs()
        guard statfs(path, &stats) == 0 else { return nil }
        let block = UInt64(stats.f_bsize)
        let total = Int64(clamping: UInt64(stats.f_blocks) * block)
        let free = Int64(clamping: UInt64(stats.f_bavail) * block)
        return (total, free)
    }

    private static func readImportantUsage(_ path: String) -> Int64? {
        try? URL(fileURLWithPath: path, isDirectory: true)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    /// Output shape: "1569396371471 bytes of quota remaining in personal account".
    static func parseICloudQuota(_ text: String) -> Int64? {
        for line in text.split(separator: "\n") where line.contains("quota remaining") {
            if let first = line.split(separator: " ").first, let bytes = Int64(first) { return bytes }
        }
        return nil
    }

    private static func readICloudQuota() -> Int64? {
        var found: Int64?
        let run = Tool.run("/usr/bin/brctl", ["quota"], timeout: 15) { line in
            guard let bytes = parseICloudQuota(String(line)) else { return false }
            found = bytes
            return true
        }
        switch run {
        case .stoppedEarly, .exited(0): return found
        default: return nil
        }
    }
}
