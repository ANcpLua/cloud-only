import CoreServices
import Foundation

/// One materialized file, as seen by `stat(2)`.
struct IndexEntry: Codable, Equatable, Sendable {
    /// Bytes actually allocated on disk. Zero means a dataless placeholder,
    /// and those are never stored - the index only holds what occupies space.
    var bytes: Int64
    var mtime: Int64
}

/// Everything kept between launches.
///
/// Stored in Application Support, deliberately NOT inside iCloud Drive: an
/// index living in the thing it indexes would become its own eviction target.
struct IndexSnapshot: Codable, Sendable {
    static let currentVersion = 2

    var version = IndexSnapshot.currentVersion
    /// FSEvents keys its history per volume. A different UUID makes any stored
    /// event id meaningless.
    var volumeUUID: String?
    /// The last event id actually DELIVERED to us.
    ///
    /// The previous implementation stamped `FSEventsGetCurrentEventId()` at
    /// save time, which is the global counter and runs ahead of what we have
    /// processed - so replay started too late and silently dropped changes.
    var lastEventID: UInt64 = 0
    var scannedAt: Date?
    var entries: [String: IndexEntry] = [:]
}

/// A census of iCloud Drive that never talks to the File Provider.
///
/// This is the whole performance story. Asking `URLResourceValues` for
/// ubiquitous keys costs one XPC round trip to `fileproviderd` PER ITEM; over
/// 30k items that is minutes of wall time and a pegged daemon - we were the
/// load we were measuring. `stat(2)` answers the only question a census needs
/// straight from the VFS:
///
///     st_blocks * 512 > 0   ->  materialized, occupies disk
///     st_blocks * 512 == 0  ->  dataless placeholder, occupies nothing
///
/// Upload state (is it safe to remove?) still needs the File Provider, but only
/// for the handful of files that are actually materialized - see the engine.
enum DriveScanner {
    /// Walks with POSIX calls only. Never follows symlinks: iCloud's root can
    /// contain known-folder links pointing back out to ~/Desktop. Never enters
    /// a cloud-only folder: it holds nothing local, and `readdir` on it blocks
    /// until fileproviderd has fetched its listing from iCloud.
    static func scan(
        root: String,
        isCloudOnly: (String) -> Bool = DriveScanner.isCloudOnly,
        shouldContinue: () -> Bool = { true },
        progress: (Int) -> Void = { _ in }
    ) -> [String: IndexEntry] {
        var entries: [String: IndexEntry] = [:]
        var stack: [String] = [root]
        var seen = 0

        while let dir = stack.popLast() {
            guard shouldContinue() else { break }
            guard !isCloudOnly(dir), let handle = opendir(dir) else { continue }
            defer { closedir(handle) }

            while let entry = readdir(handle) {
                guard shouldContinue() else { break }
                let name = withUnsafeBytes(of: entry.pointee.d_name) { raw -> String in
                    guard let base = raw.baseAddress else { return "" }
                    return String(cString: base.assumingMemoryBound(to: CChar.self))
                }
                if name.isEmpty || name == "." || name == ".." { continue }
                // Hidden entries and node_modules are skipped deliberately.
                // Measured on this Mac: hidden materialized files are < 0.01%
                // of footprint, and a node_modules tree is tens of thousands of
                // tiny files that would each cost an eviction request.
                if name.hasPrefix(".") || name == "node_modules" { continue }

                let path = dir + "/" + name
                var info = stat()
                guard lstat(path, &info) == 0 else { continue }

                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    stack.append(path)
                case S_IFREG:
                    seen += 1
                    if seen % 5_000 == 0 { progress(seen) }
                    // Only materialized files are worth remembering. A Drive
                    // that is 603 GB logical but a few hundred MB local yields
                    // an index of a few hundred entries, not 30k.
                    let bytes = Int64(info.st_blocks) * 512
                    if bytes > 0 {
                        entries[path] = IndexEntry(bytes: bytes, mtime: Int64(info.st_mtimespec.tv_sec))
                    }
                default:
                    break   // symlinks, sockets, devices: ignored
                }
            }
        }
        return entries
    }

    /// `lstat` does not fetch anything, so this is safe on any path.
    static func isCloudOnly(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && isDataless(info)
    }

    static func isDataless(_ info: stat) -> Bool { info.st_flags & UInt32(SF_DATALESS) != 0 }

    /// Re-stats one path. nil means "no longer occupies local space".
    static func entry(at path: String) -> IndexEntry? {
        var info = stat()
        guard lstat(path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let bytes = Int64(info.st_blocks) * 512
        guard bytes > 0 else { return nil }
        return IndexEntry(bytes: bytes, mtime: Int64(info.st_mtimespec.tv_sec))
    }

    /// `realpath(3)`. Foundation's `resolvingSymlinksInPath` puts `/private`
    /// back to `/var`, which is not what FSEvents reports.
    static func realPath(_ path: String) -> String {
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &resolved) != nil else { return path }
        return String(decoding: resolved.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func volumeUUID(for path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0,
              let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?
    }
}
