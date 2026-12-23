import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

// MARK: - Model

/// Perceptual fingerprint extracted from the bottom-most decoded pixel layer of a video.
/// Independent of filename, container, metadata, resolution, and compression ratio.
struct VideoFingerprint: Codable, Equatable, Sendable {
    var path: String
    var fileBytes: Int64
    var mtime: Int64
    var durationSeconds: Double
    var width: Int
    var height: Int
    var fps: Double
    var codec: String
    /// Mean Laplacian gradient energy across mid-video decoded luminance pixels.
    /// Separates crisp encodes from blurry crushed encodes at identical resolution.
    var sharpness: Double
    /// 12 full-frame 64-bit horizontal dHashes sampled at fixed fractional timestamps.
    var frameHashes: [UInt64]
    /// 12 center-crop (60%) 64-bit vertical dHashes at the same timestamps.
    /// Prevents fixed-background videos of similar duration from falsely colliding.
    var centerHashes: [UInt64]
    /// Bit i == 1 when sampled frame i has enough luminance variance to be informative
    /// (prevents pure black/fade frames from creating false matches).
    var informativeMask: UInt16

    var pixelCount: Int { max(0, width) * max(0, height) }

    var resolutionLabel: String {
        guard width > 0, height > 0 else { return "unknown" }
        return "\(width)x\(height)"
    }
}

/// Persisted local manifest of kept videos so future renamed or lower-quality copies
/// are caught even after the winning copy in iCloud Drive has been offloaded (0 bytes local).
struct VideoManifest: Codable, Equatable, Sendable {
    static let currentVersion = 2

    var version = VideoManifest.currentVersion
    /// Keyed by real path on disk.
    var entries: [String: VideoFingerprint] = [:]
}

struct VideoManifestStore: Sendable {
    var load: @Sendable () -> VideoManifest
    var save: @Sendable (VideoManifest) -> Void

    static let live = file(at: IndexStore.supportDirectory.appendingPathComponent("video-fingerprints.json"))

    static func file(at url: URL) -> VideoManifestStore {
        VideoManifestStore(
            load: {
                guard let data = try? Data(contentsOf: url),
                      let decoded = try? JSONDecoder().decode(VideoManifest.self, from: data),
                      decoded.version == VideoManifest.currentVersion else {
                    return VideoManifest()
                }
                return decoded
            },
            save: { manifest in
                guard let data = try? JSONEncoder().encode(manifest) else { return }
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            }
        )
    }

    static let none = VideoManifestStore(load: { VideoManifest() }, save: { _ in })
}

struct VideoFileMeta: Equatable, Sendable {
    var bytes: Int64
    var mtime: Int64
}

/// Effect boundary for video fingerprinting and trashing, injected for pure unit tests.
struct VideoProbe: Sendable {
    /// Returns file size and mtime only when the file is a materialized local regular file
    /// (st_blocks > 0). Returns nil for offloaded placeholders, directories, or missing files.
    var fileMeta: @Sendable (String) -> VideoFileMeta?
    var fingerprint: @Sendable (String) -> VideoFingerprint?
    var trashItem: @Sendable (String) -> Bool
    /// Checks whether a manifest path still exists on disk (lstat only; never triggers iCloud download).
    var pathExists: @Sendable (String) -> Bool

    static let live = VideoProbe(
        fileMeta: { path in
            var info = stat()
            guard lstat(path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_blocks > 0 else { return nil }
            return VideoFileMeta(bytes: Int64(info.st_size), mtime: Int64(info.st_mtimespec.tv_sec))
        },
        fingerprint: { path in LiveVideoFingerprinter.fingerprint(path: path) },
        trashItem: { path in
            let url = URL(fileURLWithPath: path)
            return (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil
        },
        pathExists: { path in
            var info = stat()
            return lstat(path, &info) == 0
        }
    )
}

// MARK: - Results

struct DuplicateDecision: Equatable, Sendable {
    var keptPath: String
    var keptResolution: String
    var keptBytes: Int64
    var trashedPath: String
    var trashedResolution: String
    var trashedBytes: Int64
    var reason: String
    var trashed: Bool
}

struct DedupeOutcome: Equatable, Sendable {
    var scannedCount = 0
    var fingerprintedCount = 0
    var decisions: [DuplicateDecision] = []
    var dryRun = false

    var trashedCount: Int { decisions.filter(\.trashed).count }
    var matchedCount: Int { decisions.count }
    var freedBytes: Int64 {
        decisions.filter(\.trashed).reduce(0) { $0 + $1.trashedBytes }
    }
    var potentialFreedBytes: Int64 {
        decisions.reduce(0) { $0 + $1.trashedBytes }
    }

    var summary: String {
        if decisions.isEmpty {
            return scannedCount == 0
                ? "No local videos found."
                : "Checked \(scannedCount == 1 ? "1 video" : "\(scannedCount) videos"), all unique."
        }
        if dryRun {
            let countText = matchedCount == 1 ? "1 duplicate" : "\(matchedCount) duplicates"
            return "Found \(countText) (\(ByteText.string(potentialFreedBytes))) across \(scannedCount) videos."
        }
        let countText = trashedCount == 1 ? "1 duplicate" : "\(trashedCount) duplicates"
        return "Moved \(countText) (\(ByteText.string(freedBytes))) to Trash, kept best quality."
    }
}

// MARK: - Pure Deduplication Engine

enum VideoDedupe {
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "ts"]
    static let sampleFractions: [Double] = [
        0.05, 0.13, 0.21, 0.29, 0.37, 0.45,
        0.53, 0.61, 0.69, 0.77, 0.85, 0.92,
    ]
    static let sharpnessSlotIndices: Set<Int> = [2, 6, 9]

    static func isVideoPath(_ path: String) -> Bool {
        let ext = ((path as NSString).pathExtension).lowercased()
        return videoExtensions.contains(ext)
    }

    /// True only when two videos have matching duration AND matching decoded visual
    /// structure across both full-frame horizontal dHashes and center-crop vertical dHashes.
    static func areSameVideo(_ a: VideoFingerprint, _ b: VideoFingerprint) -> Bool {
        guard a.durationSeconds >= 2.0, b.durationSeconds >= 2.0 else { return false }
        let minDur = min(a.durationSeconds, b.durationSeconds)
        let tolerance = max(1.2, minDur * 0.01)
        guard abs(a.durationSeconds - b.durationSeconds) <= tolerance else { return false }

        let slots = min(a.frameHashes.count, b.frameHashes.count, a.centerHashes.count, b.centerHashes.count, 16)
        var combinedDistances: [Int] = []
        var centerDistances: [Int] = []
        combinedDistances.reserveCapacity(slots)
        centerDistances.reserveCapacity(slots)

        for i in 0..<slots {
            let bit: UInt16 = 1 << UInt16(i)
            guard (a.informativeMask & bit) != 0, (b.informativeMask & bit) != 0 else { continue }
            let fullDist = (a.frameHashes[i] ^ b.frameHashes[i]).nonzeroBitCount
            let centerDist = (a.centerHashes[i] ^ b.centerHashes[i]).nonzeroBitCount
            combinedDistances.append(fullDist + centerDist)
            centerDistances.append(centerDist)
        }
        guard combinedDistances.count >= 6 else { return false }

        let sortedCombined = combinedDistances.sorted()
        let medianCombined = sortedCombined[sortedCombined.count / 2]
        let meanCombined = Double(combinedDistances.reduce(0, +)) / Double(combinedDistances.count)
        let closeRatio = Double(combinedDistances.filter { $0 <= 20 }.count) / Double(combinedDistances.count)

        let sortedCenter = centerDistances.sorted()
        let medianCenter = sortedCenter[sortedCenter.count / 2]

        return medianCombined <= 14
            && meanCombined <= 16.0
            && closeRatio >= 0.75
            && medianCenter <= 8
    }

    /// Strict total ordering for choosing the highest-quality copy to keep.
    ///
    /// 1. Higher resolution (pixel count) always wins (> 5% delta), regardless of file size.
    /// 2. At equal resolution, meaningfully higher frame rate wins (>= 1.25x, e.g. 60 vs 30 fps).
    /// 3. At equal resolution and fps, visibly sharper decoded frames win (>= 1.12x Laplacian energy).
    /// 4. At visually equal quality, the smaller (better-compressed, non-bloated) file wins.
    /// 5. Tie-breaker: cleaner filename (no `(1)` / `copy` / `__dup`), shorter name, earlier path.
    static func isBetter(_ a: VideoFingerprint, than b: VideoFingerprint) -> Bool {
        let maxPx = max(a.pixelCount, b.pixelCount)
        let minPx = min(a.pixelCount, b.pixelCount)
        if minPx > 0, Double(maxPx) / Double(minPx) > 1.05 {
            return a.pixelCount > b.pixelCount
        } else if a.pixelCount != b.pixelCount, minPx == 0 {
            return a.pixelCount > b.pixelCount
        }

        let maxFps = max(a.fps, b.fps)
        let minFps = min(a.fps, b.fps)
        if minFps > 0, maxFps / minFps >= 1.25 {
            return a.fps > b.fps
        }

        let maxSharp = max(a.sharpness, b.sharpness)
        let minSharp = min(a.sharpness, b.sharpness)
        if minSharp > 0, maxSharp / minSharp >= 1.12 {
            return a.sharpness > b.sharpness
        }

        if a.fileBytes != b.fileBytes {
            return a.fileBytes < b.fileBytes
        }

        let nameA = (a.path as NSString).lastPathComponent
        let nameB = (b.path as NSString).lastPathComponent
        let penaltyA = duplicateNamePenalty(nameA)
        let penaltyB = duplicateNamePenalty(nameB)
        if penaltyA != penaltyB { return penaltyA < penaltyB }
        if nameA.count != nameB.count { return nameA.count < nameB.count }
        return a.path < b.path
    }

    static func lossReason(winner: VideoFingerprint, loser: VideoFingerprint) -> String {
        let maxPx = max(winner.pixelCount, loser.pixelCount)
        let minPx = min(winner.pixelCount, loser.pixelCount)
        if minPx > 0, Double(maxPx) / Double(minPx) > 1.05 {
            return "lower resolution (\(loser.resolutionLabel) vs \(winner.resolutionLabel))"
        }
        let maxFps = max(winner.fps, loser.fps)
        let minFps = min(winner.fps, loser.fps)
        if minFps > 0, maxFps / minFps >= 1.25 {
            return "lower frame rate (\(Int(loser.fps.rounded())) vs \(Int(winner.fps.rounded())) fps)"
        }
        let maxSharp = max(winner.sharpness, loser.sharpness)
        let minSharp = min(winner.sharpness, loser.sharpness)
        if minSharp > 0, maxSharp / minSharp >= 1.12 {
            return "lower visual sharpness at \(loser.resolutionLabel)"
        }
        if loser.fileBytes > winner.fileBytes {
            return "same quality, larger file (\(ByteText.string(loser.fileBytes)) vs \(ByteText.string(winner.fileBytes)))"
        }
        return "duplicate copy"
    }

    private static func duplicateNamePenalty(_ name: String) -> Int {
        let lower = name.lowercased()
        var score = 0
        if lower.contains("__dup") || lower.contains(" copy") || lower.contains("_copy") { score += 3 }
        if lower.range(of: #"\(\d+\)"#, options: .regularExpression) != nil { score += 2 }
        if lower.range(of: #"_\d+\.[a-z0-9]+$"#, options: .regularExpression) != nil { score += 1 }
        return score
    }

    /// Scans a directory recursively for materialized local video files (st_blocks > 0).
    /// Never follows symlinks, never enters a cloud-only folder and never triggers
    /// iCloud downloads.
    static func collectLocalVideos(
        in directory: String, recursive: Bool = true,
        isCloudOnly: (String) -> Bool = DriveScanner.isCloudOnly
    ) -> [String] {
        var found: [String] = []
        var stack: [String] = [DriveScanner.realPath(directory)]
        while let dir = stack.popLast() {
            guard !isCloudOnly(dir), let handle = opendir(dir) else { continue }
            defer { closedir(handle) }
            while let entry = readdir(handle) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { raw -> String in
                    guard let base = raw.baseAddress else { return "" }
                    return String(cString: base.assumingMemoryBound(to: CChar.self))
                }
                if name.isEmpty || name == "." || name == ".." || name.hasPrefix(".") { continue }
                let path = dir + "/" + name
                var info = stat()
                guard lstat(path, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    if recursive { stack.append(path) }
                case S_IFREG:
                    guard isVideoPath(path), info.st_blocks > 0 else { continue }
                    found.append(path)
                default:
                    break
                }
            }
        }
        return found.sorted()
    }

    /// Deduplicates `localPaths` against each other, against optional `referencePaths`,
    /// and against existing verified manifest entries.
    ///
    /// Only items in `localPaths` can be moved to Trash: items in `referencePaths` or
    /// existing manifest items outside `localPaths` (e.g. already-offloaded videos in
    /// iCloud Drive) act as read-only references that prevent keeping worse or equal copies.
    static func run(
        localPaths: [String],
        referencePaths: [String] = [],
        probe: VideoProbe = .live,
        manifestStore: VideoManifestStore = .live,
        dryRun: Bool = false,
        minAgeSeconds: TimeInterval = 0,
        now: () -> Date = Date.init,
        shouldContinue: () -> Bool = { true },
        progress: (Int, Int) -> Void = { _, _ in }
    ) -> DedupeOutcome {
        let resolvedLocal = Array(Set(localPaths.map(DriveScanner.realPath))).sorted()
        let localSet = Set(resolvedLocal)
        let resolvedRefs = Array(Set(referencePaths.map(DriveScanner.realPath)).subtracting(localSet)).sorted()

        var outcome = DedupeOutcome(scannedCount: resolvedLocal.count, dryRun: dryRun)
        guard !resolvedLocal.isEmpty || !resolvedRefs.isEmpty else { return outcome }

        var manifest = manifestStore.load()
        // Drop stale manifest entries whose files no longer exist on disk (lstat only).
        manifest.entries = manifest.entries.filter { path, _ in probe.pathExists(path) }

        let nowEpoch = Int64(now().timeIntervalSince1970)
        let requiredAge = Int64(max(0, minAgeSeconds))

        func resolveFingerprint(for path: String) -> VideoFingerprint? {
            guard let meta = probe.fileMeta(path) else { return nil }
            if requiredAge > 0, (nowEpoch - meta.mtime) < requiredAge { return nil }
            if let cached = manifest.entries[path],
               cached.fileBytes == meta.bytes,
               cached.mtime == meta.mtime,
               cached.frameHashes.count == sampleFractions.count,
               cached.centerHashes.count == sampleFractions.count {
                return cached
            }
            guard let fp = probe.fingerprint(path) else { return nil }
            manifest.entries[path] = fp
            return fp
        }

        let totalWork = resolvedRefs.count + resolvedLocal.count
        var doneWork = 0

        for refPath in resolvedRefs {
            guard shouldContinue() else { break }
            doneWork += 1
            progress(doneWork, totalWork)
            _ = resolveFingerprint(for: refPath)
        }

        var localFingerprints: [VideoFingerprint] = []
        localFingerprints.reserveCapacity(resolvedLocal.count)
        for path in resolvedLocal {
            guard shouldContinue() else { break }
            doneWork += 1
            progress(doneWork, totalWork)
            if let fp = resolveFingerprint(for: path) {
                localFingerprints.append(fp)
            }
        }
        outcome.fingerprintedCount = localFingerprints.count

        // Combine local targets with read-only external references (manifest + referencePaths).
        let externalRefs = manifest.entries.values
            .filter { !localSet.contains($0.path) }
            .sorted { $0.path < $1.path }
        let all = localFingerprints + externalRefs
        guard all.count >= 2 else {
            if !dryRun { manifestStore.save(manifest) }
            return outcome
        }

        // Union-Find over duration-compatible visual matches.
        var parent = Array(0..<all.count)
        func find(_ x: Int) -> Int {
            var cur = x
            while parent[cur] != cur {
                parent[cur] = parent[parent[cur]]
                cur = parent[cur]
            }
            return cur
        }
        func unite(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        // Sort indices by duration so pairwise checks skip incompatible durations immediately.
        let byDuration = all.indices.sorted { all[$0].durationSeconds < all[$1].durationSeconds }
        for posA in 0..<byDuration.count {
            let i = byDuration[posA]
            let a = all[i]
            let maxGap = max(1.2, a.durationSeconds * 0.015)
            for posB in (posA + 1)..<byDuration.count {
                let j = byDuration[posB]
                let b = all[j]
                if b.durationSeconds - a.durationSeconds > maxGap { break }
                // No need to compare two external references with each other.
                guard localSet.contains(a.path) || localSet.contains(b.path) else { continue }
                if areSameVideo(a, b) {
                    unite(i, j)
                }
            }
        }

        var clusters: [Int: [VideoFingerprint]] = [:]
        for idx in all.indices {
            clusters[find(idx), default: []].append(all[idx])
        }

        var decisions: [DuplicateDecision] = []
        for group in clusters.values where group.count >= 2 {
            guard group.contains(where: { localSet.contains($0.path) }) else { continue }
            let ranked = group.sorted { isBetter($0, than: $1) }
            let winner = ranked[0]
            for loser in ranked.dropFirst() where localSet.contains(loser.path) {
                let reason = lossReason(winner: winner, loser: loser)
                let didTrash = dryRun ? false : probe.trashItem(loser.path)
                if didTrash {
                    manifest.entries.removeValue(forKey: loser.path)
                }
                decisions.append(DuplicateDecision(
                    keptPath: winner.path,
                    keptResolution: winner.resolutionLabel,
                    keptBytes: winner.fileBytes,
                    trashedPath: loser.path,
                    trashedResolution: loser.resolutionLabel,
                    trashedBytes: loser.fileBytes,
                    reason: reason,
                    trashed: didTrash
                ))
            }
        }

        decisions.sort { $0.trashedBytes > $1.trashedBytes }
        outcome.decisions = decisions
        if !dryRun { manifestStore.save(manifest) }
        return outcome
    }
}

// MARK: - Live AVFoundation + FFmpeg Fingerprinter

enum LiveVideoFingerprinter {
    static func fingerprint(path: String) -> VideoFingerprint? {
        var info = stat()
        guard lstat(path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_blocks > 0 else { return nil }
        let fileBytes = Int64(info.st_size)
        let mtime = Int64(info.st_mtimespec.tv_sec)

        if let av = fingerprintWithAVFoundation(path: path, fileBytes: fileBytes, mtime: mtime) {
            return av
        }
        return fingerprintWithFFmpeg(path: path, fileBytes: fileBytes, mtime: mtime)
    }

    private static func fingerprintWithAVFoundation(path: String, fileBytes: Int64, mtime: Int64) -> VideoFingerprint? {
        let url = URL(fileURLWithPath: path)
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var duration: Double = 0
            var width = 0
            var height = 0
            var fps: Double = 0
            var codec = ""
            var valid = false
        }
        let box = Box()

        Task.detached(priority: .utility) {
            defer { sem.signal() }
            guard let tracks = try? await asset.loadTracks(withMediaType: .video),
                  let track = tracks.first,
                  let durationTime = try? await asset.load(.duration) else { return }
            let duration = CMTimeGetSeconds(durationTime)
            guard duration.isFinite, duration >= 2.0 else { return }
            let natural = (try? await track.load(.naturalSize)) ?? .zero
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let oriented = natural.applying(transform)
            let fps = Double((try? await track.load(.nominalFrameRate)) ?? 0)
            let descriptions = (try? await track.load(.formatDescriptions)) ?? []
            var codec = ""
            if let desc = descriptions.first {
                let code = CMFormatDescriptionGetMediaSubType(desc)
                let bytes: [UInt8] = [
                    UInt8((code >> 24) & 0xFF),
                    UInt8((code >> 16) & 0xFF),
                    UInt8((code >> 8) & 0xFF),
                    UInt8(code & 0xFF),
                ]
                codec = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            }
            box.duration = duration
            box.width = Int(abs(oriented.width).rounded())
            box.height = Int(abs(oriented.height).rounded())
            box.fps = fps
            box.codec = codec
            box.valid = box.width > 0 && box.height > 0
        }
        sem.wait()
        guard box.valid else { return nil }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        // Tight timestamp tolerance guarantees identical frames across different GOP keyframe intervals.
        let tol = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tol
        generator.requestedTimeToleranceAfter = tol

        var hashes: [UInt64] = []
        var centers: [UInt64] = []
        hashes.reserveCapacity(VideoDedupe.sampleFractions.count)
        centers.reserveCapacity(VideoDedupe.sampleFractions.count)
        var mask: UInt16 = 0
        var sharpnessSamples: [Double] = []

        for (slot, fraction) in VideoDedupe.sampleFractions.enumerated() {
            let t = CMTime(seconds: box.duration * fraction, preferredTimescale: 600)
            let imgSem = DispatchSemaphore(value: 0)
            final class ImgBox: @unchecked Sendable { var image: CGImage? }
            let imgBox = ImgBox()
            generator.generateCGImageAsynchronously(for: t) { image, _, _ in
                imgBox.image = image
                imgSem.signal()
            }
            imgSem.wait()

            if let cgImage = imgBox.image {
                let (hash, informative) = horizontalDHash(of: cgImage)
                let (centerHash, centerInformative) = centerVerticalDHash(of: cgImage)
                hashes.append(hash)
                centers.append(centerHash)
                if informative && centerInformative { mask |= (1 << UInt16(slot)) }
                if VideoDedupe.sharpnessSlotIndices.contains(slot) {
                    let s = laplacianSharpness(of: cgImage)
                    if s > 0 { sharpnessSamples.append(s) }
                }
            } else {
                hashes.append(0)
                centers.append(0)
            }
        }

        let meanSharpness = sharpnessSamples.isEmpty
            ? 0
            : sharpnessSamples.reduce(0, +) / Double(sharpnessSamples.count)

        return VideoFingerprint(
            path: path,
            fileBytes: fileBytes,
            mtime: mtime,
            durationSeconds: box.duration,
            width: box.width,
            height: box.height,
            fps: box.fps,
            codec: box.codec,
            sharpness: meanSharpness,
            frameHashes: hashes,
            centerHashes: centers,
            informativeMask: mask
        )
    }

    /// Fallback for non-Apple containers (.mkv, .webm, .avi) when Homebrew ffmpeg/ffprobe is installed.
    private static func fingerprintWithFFmpeg(path: String, fileBytes: Int64, mtime: Int64) -> VideoFingerprint? {
        guard let ffprobe = findTool("ffprobe"), let ffmpeg = findTool("ffmpeg") else { return nil }
        var probeJSON = ""
        let probeRun = Tool.run(
            ffprobe,
            ["-v", "error", "-select_streams", "v:0",
             "-show_entries", "stream=width,height,codec_name,r_frame_rate:format=duration",
             "-of", "json", path],
            timeout: 15
        ) { line in
            probeJSON += line
            return false
        }
        guard probeRun == .exited(0),
              let data = probeJSON.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = parsed["streams"] as? [[String: Any]],
              let stream = streams.first,
              let format = parsed["format"] as? [String: Any],
              let durStr = format["duration"] as? String,
              let duration = Double(durStr), duration >= 2.0 else { return nil }

        let width = stream["width"] as? Int ?? 0
        let height = stream["height"] as? Int ?? 0
        guard width > 0, height > 0 else { return nil }
        let codec = stream["codec_name"] as? String ?? ""
        let fps = parseFrameRate(stream["r_frame_rate"] as? String ?? "")

        var hashes: [UInt64] = []
        var centers: [UInt64] = []
        var mask: UInt16 = 0
        var sharpnessSamples: [Double] = []
        let sharpW = width >= height ? 320 : 180
        let sharpH = width >= height ? 180 : 320

        for (slot, fraction) in VideoDedupe.sampleFractions.enumerated() {
            let ts = String(format: "%.3f", duration * fraction)
            guard let fullPixels = extractGrayscaleFrame(
                ffmpeg: ffmpeg, path: path, timestamp: ts,
                filter: "scale=9:8,format=gray", expectedBytes: 72
            ), let centerPixels = extractGrayscaleFrame(
                ffmpeg: ffmpeg, path: path, timestamp: ts,
                filter: "crop=iw*0.6:ih*0.6:iw*0.2:ih*0.2,scale=8:9,format=gray", expectedBytes: 72
            ) else {
                hashes.append(0)
                centers.append(0)
                continue
            }
            let (hash, informative) = horizontalDHash(from9x8Gray: fullPixels)
            let (centerHash, centerInformative) = verticalDHash(from8x9Gray: centerPixels)
            hashes.append(hash)
            centers.append(centerHash)
            if informative && centerInformative { mask |= (1 << UInt16(slot)) }
            if VideoDedupe.sharpnessSlotIndices.contains(slot),
               let sharpPixels = extractGrayscaleFrame(
                ffmpeg: ffmpeg, path: path, timestamp: ts,
                filter: "scale=\(sharpW):\(sharpH),format=gray", expectedBytes: sharpW * sharpH
               ) {
                let s = laplacianEnergy(gray: sharpPixels, width: sharpW, height: sharpH)
                if s > 0 { sharpnessSamples.append(s) }
            }
        }

        let meanSharpness = sharpnessSamples.isEmpty
            ? 0
            : sharpnessSamples.reduce(0, +) / Double(sharpnessSamples.count)

        return VideoFingerprint(
            path: path,
            fileBytes: fileBytes,
            mtime: mtime,
            durationSeconds: duration,
            width: width,
            height: height,
            fps: fps,
            codec: codec,
            sharpness: meanSharpness,
            frameHashes: hashes,
            centerHashes: centers,
            informativeMask: mask
        )
    }

    private static func findTool(_ name: String) -> String? {
        for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
            let candidate = dir + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static func parseFrameRate(_ text: String) -> Double {
        let parts = text.split(separator: "/")
        if parts.count == 2, let n = Double(parts[0]), let d = Double(parts[1]), d > 0 { return n / d }
        return Double(text) ?? 0
    }

    private static func extractGrayscaleFrame(
        ffmpeg: String, path: String, timestamp: String, filter: String, expectedBytes: Int
    ) -> [UInt8]? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: ffmpeg)
        task.arguments = [
            "-nostdin", "-v", "error", "-ss", timestamp, "-i", path,
            "-frames:v", "1", "-vf", filter,
            "-f", "rawvideo", "pipe:1",
        ]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(expectedBytes)
        let fd = pipe.fileHandleForReading.fileDescriptor
        var buf = [UInt8](repeating: 0, count: 4096)
        while out.count < expectedBytes {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            out.append(contentsOf: buf[..<n])
        }
        try? pipe.fileHandleForReading.close()
        task.waitUntilExit()
        return out.count >= expectedBytes ? Array(out.prefix(expectedBytes)) : nil
    }

    // MARK: - Pixel Math (dHash & Sharpness)

    static func horizontalDHash(of image: CGImage) -> (hash: UInt64, informative: Bool) {
        let pixels = renderGrayscale(image, width: 9, height: 8, quality: .medium)
        return horizontalDHash(from9x8Gray: pixels)
    }

    static func centerVerticalDHash(of image: CGImage) -> (hash: UInt64, informative: Bool) {
        let cropRect = CGRect(
            x: Double(image.width) * 0.2,
            y: Double(image.height) * 0.2,
            width: max(1, Double(image.width) * 0.6),
            height: max(1, Double(image.height) * 0.6)
        )
        let cropped = image.cropping(to: cropRect) ?? image
        let pixels = renderGrayscale(cropped, width: 8, height: 9, quality: .medium)
        return verticalDHash(from8x9Gray: pixels)
    }

    static func horizontalDHash(from9x8Gray pixels: [UInt8]) -> (hash: UInt64, informative: Bool) {
        guard pixels.count >= 72 else { return (0, false) }
        let informative = luminanceStdDev(pixels.prefix(72)) >= 4.0
        var hash: UInt64 = 0
        var bit: UInt64 = 1
        for y in 0..<8 {
            let row = y * 9
            for x in 0..<8 {
                if pixels[row + x] > pixels[row + x + 1] {
                    hash |= bit
                }
                bit <<= 1
            }
        }
        return (hash, informative)
    }

    static func verticalDHash(from8x9Gray pixels: [UInt8]) -> (hash: UInt64, informative: Bool) {
        guard pixels.count >= 72 else { return (0, false) }
        let informative = luminanceStdDev(pixels.prefix(72)) >= 4.0
        var hash: UInt64 = 0
        var bit: UInt64 = 1
        for y in 0..<8 {
            let row = y * 8
            let nextRow = (y + 1) * 8
            for x in 0..<8 {
                if pixels[row + x] > pixels[nextRow + x] {
                    hash |= bit
                }
                bit <<= 1
            }
        }
        return (hash, informative)
    }

    private static func luminanceStdDev(_ slice: ArraySlice<UInt8>) -> Double {
        guard !slice.isEmpty else { return 0 }
        let count = Double(slice.count)
        var sum = 0.0
        for p in slice { sum += Double(p) }
        let mean = sum / count
        var variance = 0.0
        for p in slice {
            let d = Double(p) - mean
            variance += d * d
        }
        return sqrt(variance / count)
    }

    private static func renderGrayscale(_ image: CGImage, width: Int, height: Int, quality: CGInterpolationQuality) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        pixels.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                    space: colorSpace, bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            ctx.interpolationQuality = quality
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    /// Computes mean Laplacian edge energy on an orientation-matched 320x180 grayscale sample
    /// (captures real compression blur vs detail sharpness at the same resolution).
    static func laplacianSharpness(of image: CGImage) -> Double {
        let w = image.width >= image.height ? 320 : 180
        let h = image.width >= image.height ? 180 : 320
        let pixels = renderGrayscale(image, width: w, height: h, quality: .high)
        return laplacianEnergy(gray: pixels, width: w, height: h)
    }

    static func laplacianEnergy(gray: [UInt8], width: Int, height: Int) -> Double {
        guard width > 2, height > 2, gray.count >= width * height else { return 0 }
        var total = 0.0
        let count = (width - 2) * (height - 2)
        for y in 1..<(height - 1) {
            let row = y * width
            for x in 1..<(width - 1) {
                let c = Int(gray[row + x])
                let lap = 4 * c
                    - Int(gray[row + x - 1])
                    - Int(gray[row + x + 1])
                    - Int(gray[row - width + x])
                    - Int(gray[row + width + x])
                total += Double(abs(lap))
            }
        }
        return total / Double(count)
    }
}
