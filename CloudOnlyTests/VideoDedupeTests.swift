import Foundation
import Testing
@testable import CloudOnly

@Suite("Perceptual video deduplication")
struct VideoDedupeTests {
    private static let baseHashes: [UInt64] = [
        0xF0F0_0F0F_AA55_1234, 0x1122_3344_5566_7788, 0xCAFE_BABE_DEAD_BEEF,
        0x0102_0304_0506_0708, 0x89AB_CDEF_0123_4567, 0x55AA_55AA_33CC_33CC,
        0xAAAA_5555_FFFF_0000, 0x1357_9BDF_2468_ACE0, 0x7654_3210_FEDC_BA98,
        0x0F1E_2D3C_4B5A_6978, 0x9988_7766_5544_3322, 0xABCD_EF01_2345_6789,
    ]
    private static let baseCenters: [UInt64] = [
        0x0F0F_F0F0_55AA_4321, 0x8877_6655_4433_2211, 0xBEEF_DEAD_BABE_CAFE,
        0x0807_0605_0403_0201, 0x7654_3210_FEDC_BA98, 0xCC33_CC33_AA55_AA55,
        0x0000_FFFF_5555_AAAA, 0x0ECA_8642_FDB9_7531, 0x89AB_CDEF_0123_4567,
        0x8796_A5B4_C3D2_E1F0, 0x2233_4455_6677_8899, 0x9876_5432_10FE_DCBA,
    ]
    private static let allInformative: UInt16 = 0x0FFF

    private func makeFP(
        path: String,
        bytes: Int64 = 500_000_000,
        mtime: Int64 = 1_000,
        duration: Double = 600,
        width: Int = 1920,
        height: Int = 1080,
        fps: Double = 30,
        sharpness: Double = 15.0,
        frameHashes: [UInt64] = VideoDedupeTests.baseHashes,
        centerHashes: [UInt64] = VideoDedupeTests.baseCenters,
        mask: UInt16 = VideoDedupeTests.allInformative
    ) -> VideoFingerprint {
        VideoFingerprint(
            path: path,
            fileBytes: bytes,
            mtime: mtime,
            durationSeconds: duration,
            width: width,
            height: height,
            fps: fps,
            codec: "avc1",
            sharpness: sharpness,
            frameHashes: frameHashes,
            centerHashes: centerHashes,
            informativeMask: mask
        )
    }

    // MARK: - Visual matching

    @Test("Identical visual frames with small compression bit-flips and slightly drifted duration match")
    func matchesReencodedDuplicate() {
        let a = makeFP(path: "/v/orig.mp4", duration: 600.0, width: 1920, height: 1080)
        // Flip 3 bits per full hash and 2 bits per center hash (typical re-encode noise)
        let b = makeFP(
            path: "/v/renamed_phone.mp4",
            duration: 600.8,
            width: 1280,
            height: 720,
            frameHashes: Self.baseHashes.map { $0 ^ 0b10101 },
            centerHashes: Self.baseCenters.map { $0 ^ 0b11 }
        )
        #expect(VideoDedupe.areSameVideo(a, b))
    }

    @Test("Different duration videos never match even if hashes happen to be close")
    func rejectsDifferentDuration() {
        let full = makeFP(path: "/v/full.mp4", duration: 600.0)
        let clip = makeFP(path: "/v/clip.mp4", duration: 540.0)
        #expect(!VideoDedupe.areSameVideo(full, clip))
    }

    @Test("Fixed-background room video with different center subject is rejected")
    func rejectsFixedBackgroundDifferentSubject() {
        let a = makeFP(path: "/v/stream1.mp4", duration: 600.0)
        // Same full-frame outer background, completely different center subject
        let b = makeFP(
            path: "/v/stream2.mp4",
            duration: 600.0,
            frameHashes: Self.baseHashes,
            centerHashes: Self.baseCenters.map { ~$0 }
        )
        #expect(!VideoDedupe.areSameVideo(a, b))
    }

    @Test("Black or uninformative frames cannot trigger false positive matches")
    func rejectsUninformativeBlackFrames() {
        let a = makeFP(path: "/v/dark1.mp4", mask: 0b0000_0001_1111) // only 5 informative (< 6 required)
        let b = makeFP(path: "/v/dark2.mp4", mask: 0b0000_0001_1111)
        #expect(!VideoDedupe.areSameVideo(a, b))
    }

    // MARK: - Quality ranking

    @Test("Higher resolution always beats lower resolution regardless of file size")
    func resolutionBeatsFileSize() {
        let sharp1080pSmall = makeFP(path: "/v/1080p.mp4", bytes: 450_000_000, width: 1920, height: 1080)
        let bloated720pHuge = makeFP(path: "/v/720p_bloated.mp4", bytes: 2_100_000_000, width: 1280, height: 720)
        #expect(VideoDedupe.isBetter(sharp1080pSmall, than: bloated720pHuge))
        #expect(!VideoDedupe.isBetter(bloated720pHuge, than: sharp1080pSmall))
        #expect(VideoDedupe.lossReason(winner: sharp1080pSmall, loser: bloated720pHuge).contains("lower resolution"))
    }

    @Test("Higher frame rate beats lower frame rate at equal resolution")
    func fpsBeatsLowerFpsAtEqualResolution() {
        let fps60 = makeFP(path: "/v/60fps.mp4", bytes: 900_000_000, fps: 60)
        let fps30 = makeFP(path: "/v/30fps.mp4", bytes: 500_000_000, fps: 30)
        #expect(VideoDedupe.isBetter(fps60, than: fps30))
        #expect(VideoDedupe.lossReason(winner: fps60, loser: fps30).contains("lower frame rate"))
    }

    @Test("Sharper decoded frames win over blurry re-encode at equal resolution and fps")
    func sharpnessBeatsBlurryEncode() {
        let crisp = makeFP(path: "/v/crisp.mp4", bytes: 1_200_000_000, sharpness: 18.0)
        let blurry = makeFP(path: "/v/blurry.mp4", bytes: 700_000_000, sharpness: 11.0)
        #expect(VideoDedupe.isBetter(crisp, than: blurry))
        #expect(VideoDedupe.lossReason(winner: crisp, loser: blurry).contains("lower visual sharpness"))
    }

    @Test("At equal visual quality, the smaller non-bloated file wins")
    func smallerWinsAtEqualVisualQuality() {
        let efficient = makeFP(path: "/v/clean.mp4", bytes: 600_000_000, sharpness: 15.0)
        let bloated = makeFP(path: "/v/bloated.mp4", bytes: 1_900_000_000, sharpness: 15.5)
        #expect(VideoDedupe.isBetter(efficient, than: bloated))
        #expect(VideoDedupe.lossReason(winner: efficient, loser: bloated).contains("same quality, larger file"))
    }

    @Test("Identical quality and size prefers cleaner original filename over (1) or copy suffix")
    func cleanerFilenameTieBreaker() {
        let clean = makeFP(path: "/v/vacation.mp4", bytes: 500_000_000)
        let dup = makeFP(path: "/v/vacation (1).mp4", bytes: 500_000_000)
        #expect(VideoDedupe.isBetter(clean, than: dup))
        #expect(!VideoDedupe.isBetter(dup, than: clean))
    }

    // MARK: - Orchestration & manifest

    @Test("Run trashes losers, preserves winner, and respects dry-run without mutating manifest")
    func runAndDryRun() {
        let hi = makeFP(path: "/fake/a_1080p.mp4", bytes: 700_000_000, width: 1920, height: 1080)
        let lo = makeFP(path: "/fake/b_480p.mp4", bytes: 900_000_000, width: 854, height: 480)
        let unique = makeFP(
            path: "/fake/c_other.mp4",
            bytes: 400_000_000,
            duration: 950,
            frameHashes: Self.baseHashes.map { ~$0 },
            centerHashes: Self.baseCenters.map { ~$0 }
        )
        let byPath = [hi.path: hi, lo.path: lo, unique.path: unique]

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var trashed: [String] = []
            var savedManifest: VideoManifest?
            func trash(_ p: String) { lock.withLock { trashed.append(p) } }
            func save(_ m: VideoManifest) { lock.withLock { savedManifest = m } }
        }
        let box = Box()
        let probe = VideoProbe(
            fileMeta: { p in byPath[p].map { VideoFileMeta(bytes: $0.fileBytes, mtime: $0.mtime) } },
            fingerprint: { p in byPath[p] },
            trashItem: { p in box.trash(p); return true },
            pathExists: { p in byPath[p] != nil }
        )
        let store = VideoManifestStore(load: { VideoManifest() }, save: { box.save($0) })

        let dry = VideoDedupe.run(localPaths: Array(byPath.keys), probe: probe, manifestStore: store, dryRun: true)
        #expect(dry.dryRun)
        #expect(dry.matchedCount == 1)
        #expect(dry.trashedCount == 0)
        #expect(dry.potentialFreedBytes == 900_000_000)
        #expect(box.trashed.isEmpty)
        #expect(box.savedManifest == nil)

        let live = VideoDedupe.run(localPaths: Array(byPath.keys), probe: probe, manifestStore: store, dryRun: false)
        #expect(live.trashedCount == 1)
        #expect(live.freedBytes == 900_000_000)
        #expect(box.trashed == [lo.path])
        #expect(box.savedManifest?.entries[hi.path] != nil)
        #expect(box.savedManifest?.entries[unique.path] != nil)
        #expect(box.savedManifest?.entries[lo.path] == nil)
    }

    @Test("Already-offloaded manifest winner blocks re-uploading worse duplicate without touching cloud copy")
    func offloadedManifestBlocksWorseDuplicate() {
        let offloadedWinner = makeFP(path: "/icloud/master_4k.mp4", bytes: 2_000_000_000, width: 3840, height: 2160)
        let newPhoneCopy = makeFP(path: "/downloads/phone_720p.mp4", bytes: 400_000_000, width: 1280, height: 720)

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var trashed: [String] = []
            func trash(_ p: String) { lock.withLock { trashed.append(p) } }
        }
        let box = Box()
        let probe = VideoProbe(
            fileMeta: { p in
                // Offloaded iCloud file has st_blocks == 0 so fileMeta returns nil
                p == newPhoneCopy.path ? VideoFileMeta(bytes: newPhoneCopy.fileBytes, mtime: newPhoneCopy.mtime) : nil
            },
            fingerprint: { p in p == newPhoneCopy.path ? newPhoneCopy : nil },
            trashItem: { p in box.trash(p); return true },
            // Offloaded placeholder still exists via lstat
            pathExists: { p in p == offloadedWinner.path || p == newPhoneCopy.path }
        )
        let store = VideoManifestStore(
            load: { VideoManifest(entries: [offloadedWinner.path: offloadedWinner]) },
            save: { _ in }
        )

        let outcome = VideoDedupe.run(localPaths: [newPhoneCopy.path], probe: probe, manifestStore: store)
        #expect(outcome.trashedCount == 1)
        #expect(box.trashed == [newPhoneCopy.path])
        #expect(outcome.decisions.first?.keptPath == offloadedWinner.path)
    }

    @Test("Strictly higher-quality local video is kept even when lower-quality copy exists in manifest")
    func betterLocalCopyIsKeptAgainstOffloadedManifest() {
        let offloaded720 = makeFP(path: "/icloud/old_720p.mp4", bytes: 400_000_000, width: 1280, height: 720)
        let new4K = makeFP(path: "/downloads/new_4k.mp4", bytes: 3_000_000_000, width: 3840, height: 2160)

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var trashed: [String] = []
            func trash(_ p: String) { lock.withLock { trashed.append(p) } }
        }
        let box = Box()
        let probe = VideoProbe(
            fileMeta: { p in p == new4K.path ? VideoFileMeta(bytes: new4K.fileBytes, mtime: new4K.mtime) : nil },
            fingerprint: { p in p == new4K.path ? new4K : nil },
            trashItem: { p in box.trash(p); return true },
            pathExists: { _ in true }
        )
        let store = VideoManifestStore(
            load: { VideoManifest(entries: [offloaded720.path: offloaded720]) },
            save: { _ in }
        )

        let outcome = VideoDedupe.run(localPaths: [new4K.path], probe: probe, manifestStore: store)
        #expect(outcome.trashedCount == 0)
        #expect(box.trashed.isEmpty)
    }

    @Test("Deleted manifest entries are pruned and cannot falsely trash newly arriving videos")
    func staleManifestEntriesArePruned() {
        let deleted = makeFP(path: "/icloud/deleted_4k.mp4", width: 3840, height: 2160)
        let arriving = makeFP(path: "/downloads/arriving_720p.mp4", width: 1280, height: 720)

        let probe = VideoProbe(
            fileMeta: { p in p == arriving.path ? VideoFileMeta(bytes: arriving.fileBytes, mtime: arriving.mtime) : nil },
            fingerprint: { p in p == arriving.path ? arriving : nil },
            trashItem: { _ in Issue.record("must not trash against deleted manifest entry"); return true },
            pathExists: { p in p == arriving.path }
        )
        let store = VideoManifestStore(
            load: { VideoManifest(entries: [deleted.path: deleted]) },
            save: { _ in }
        )

        let outcome = VideoDedupe.run(localPaths: [arriving.path], probe: probe, manifestStore: store)
        #expect(outcome.decisions.isEmpty)
    }

    // MARK: - Pixel math

    @Test("dHash marks solid black frames uninformative and produces stable bits for gradients")
    func pixelDHashMath() {
        let black = [UInt8](repeating: 0, count: 72)
        let (_, blackInfo) = LiveVideoFingerprinter.horizontalDHash(from9x8Gray: black)
        #expect(!blackInfo)

        var horizGradient = [UInt8](repeating: 0, count: 72)
        for y in 0..<8 {
            for x in 0..<9 {
                horizGradient[y * 9 + x] = UInt8(240 - x * 25)
            }
        }
        let (hHash, hInfo) = LiveVideoFingerprinter.horizontalDHash(from9x8Gray: horizGradient)
        #expect(hInfo)
        #expect(hHash == UInt64.max, "strictly decreasing left-to-right sets all 64 bits")

        var vertGradient = [UInt8](repeating: 0, count: 72)
        for y in 0..<9 {
            for x in 0..<8 {
                vertGradient[y * 8 + x] = UInt8(240 - y * 25)
            }
        }
        let (vHash, vInfo) = LiveVideoFingerprinter.verticalDHash(from8x9Gray: vertGradient)
        #expect(vInfo)
        #expect(vHash == UInt64.max, "strictly decreasing top-to-bottom sets all 64 bits")
    }

    @Test("Laplacian sharpness cleanly separates crisp edges from blurred/uniform pixels")
    func laplacianSharpnessSeparation() {
        let w = 32, h = 32
        var checker = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                checker[y * w + x] = ((x + y) % 2 == 0) ? 220 : 20
            }
        }
        let uniform = [UInt8](repeating: 120, count: w * h)
        let sharpScore = LiveVideoFingerprinter.laplacianEnergy(gray: checker, width: w, height: h)
        let flatScore = LiveVideoFingerprinter.laplacianEnergy(gray: uniform, width: w, height: h)
        #expect(sharpScore > 100.0)
        #expect(flatScore == 0.0)
    }
}
