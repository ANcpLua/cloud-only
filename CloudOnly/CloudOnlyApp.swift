import AppKit
import SwiftUI

/// Entry point. `--sweep` runs one census-plus-removal pass and exits,
/// `--clean-cache` cleans orphaned bird upload cache when idle and exits,
/// `--dedupe` compares local videos at the decoded frame layer and moves worse duplicates to Trash;
/// without any flag, the menu bar app launches.
@main
enum CloudOnlyMain {
    @MainActor
    static func main() {
        failInsteadOfWaitingForICloud()
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--dedupe") {
            HeadlessDedupe.run(arguments: args)
        } else if args.contains("--clean-cache") {
            HeadlessSweep.run(trigger: .cleanCache)
        } else if args.contains("--sweep") {
            HeadlessSweep.run(trigger: .headless)
        } else {
            CloudOnlyApp.main()
        }
    }

    /// Opening a cloud-only file or folder returns EDEADLK at once instead of
    /// blocking until iCloud has delivered it, wherever in the app it happens.
    nonisolated static func failInsteadOfWaitingForICloud() {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS,
                       IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
    }
}

@MainActor
struct CloudOnlyApp: App {
    /// The scene owns the model: a scene observes only what it holds itself.
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            // `MenuBarExtra` builds its content lazily, only when the menu is
            // opened; the label renders at launch, so activation lives here.
            // Rendering a non-template NSImage preserves vibrant status colors
            // in the macOS menu bar instead of forcing monochrome template tint.
            Image(nsImage: MenuBarIcon.render(model.menuBarBadge))
                .accessibilityLabel("Cloud Only")
                .task { model.activate() }
        }
        .menuBarExtraStyle(.window)
    }
}

/// Renders a crisp colored SF Symbol for the macOS menu bar.
enum MenuBarIcon {
    static func render(_ badge: MenuBarBadge) -> NSImage {
        let color = nsColor(for: badge.tone)
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let base = NSImage(systemSymbolName: badge.symbol, accessibilityDescription: "Cloud Only"),
              let configured = base.withSymbolConfiguration(config) else {
            return NSImage(systemSymbolName: "icloud", accessibilityDescription: "Cloud Only") ?? NSImage()
        }
        let size = configured.size
        let rendered = NSImage(size: size, flipped: false) { rect in
            configured.draw(in: rect)
            return true
        }
        rendered.isTemplate = (badge.tone == .neutral)
        return rendered
    }

    private static func nsColor(for tone: MenuBarTone) -> NSColor {
        switch tone {
        case .clear: .systemGreen
        case .uploading: .systemBlue
        case .attention: .systemOrange
        case .error: .systemRed
        case .neutral: .labelColor
        }
    }
}

enum HeadlessSweep {
    static func run(trigger: SweepOutcome.Trigger = .headless) {
        let outcome = CloudDriveEngine().sweepSynchronously(trigger: trigger)
        let stats = outcome.stats
        var lines: [String] = []
        if trigger == .cleanCache {
            lines.append("cache: \(outcome.summary)")
        } else {
            lines.append(
                "swept: freed \(ByteText.string(outcome.freedBytes)) from \(outcome.evictedCount) item(s)"
                    + (outcome.brctlFallbackCount > 0 ? " (\(outcome.brctlFallbackCount) via brctl)" : "")
                    + "; \(ByteText.string(stats.localBytes)) still local across \(stats.localFileCount) item(s)"
            )
            // The same sentence the UI shows, so log and window never disagree.
            lines.append("  reported: \(outcome.summary)")
            if let explanation = stats.blockedExplanation { lines.append("  because:  \(explanation)") }
        }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        FileHandle.standardOutput.write(Data("[\(timestamp)] \(lines.joined(separator: "\n"))\n".utf8))
    }
}

enum HeadlessDedupe {
    static func run(arguments: [String]) {
        var dryRun = false
        var targetDirs: [String] = []
        var referenceDirs: [String] = []
        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--dedupe":
                break
            case "--dry-run":
                dryRun = true
            case "--reference":
                if i + 1 < arguments.count {
                    i += 1
                    referenceDirs.append(arguments[i])
                }
            default:
                if !arg.hasPrefix("-") {
                    targetDirs.append(arg)
                }
            }
            i += 1
        }

        guard !targetDirs.isEmpty else {
            let usage = "usage: Cloud Only --dedupe [--dry-run] [--reference <dir>] <folder> [<folder> ...]\n"
            FileHandle.standardError.write(Data(usage.utf8))
            exit(2)
        }

        let localPaths = targetDirs.flatMap { VideoDedupe.collectLocalVideos(in: $0) }
        let refPaths = referenceDirs.flatMap { VideoDedupe.collectLocalVideos(in: $0) }
        let outcome = VideoDedupe.run(
            localPaths: localPaths,
            referencePaths: refPaths,
            dryRun: dryRun,
            progress: { done, total in
                FileHandle.standardError.write(Data("  [\(done)/\(total)] fingerprinting...\r".utf8))
            }
        )
        if !localPaths.isEmpty || !refPaths.isEmpty {
            FileHandle.standardError.write(Data("\n".utf8))
        }

        var lines: [String] = []
        for decision in outcome.decisions {
            let action = dryRun ? "WOULD TRASH" : (decision.trashed ? "TRASHED" : "FAILED TO TRASH")
            let loserName = (decision.trashedPath as NSString).lastPathComponent
            let winnerName = (decision.keptPath as NSString).lastPathComponent
            lines.append(
                "\(action): \(loserName) (\(decision.trashedResolution), \(ByteText.string(decision.trashedBytes)))"
                    + " -> kept \(winnerName) (\(decision.keptResolution), \(ByteText.string(decision.keptBytes)))"
                    + " | \(decision.reason)"
            )
        }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        lines.append("[\(timestamp)] dedupe: \(outcome.summary)")
        FileHandle.standardOutput.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }
}
