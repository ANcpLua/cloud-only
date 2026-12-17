import SwiftUI

/// Clean, human-readable menu bar panel:
/// hero status matching the colored menu bar icon, live upload/download banner,
/// non-zero local file breakdown + folders, Mac/iCloud/temp-file storage,
/// one context-aware button, and automatic cleanup switch.
struct MenuView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            heroHeader

            if hasActiveTransfer {
                transferCard
            }

            if let stats = model.stats, stats.localFileCount > 0 {
                localFilesCard(stats)
            }

            if let storage = model.storage {
                storageCard(storage)
            }

            actionSection

            Divider().opacity(0.35)
            automationRow
            footer
        }
        .padding(14)
        .frame(width: 318)
        .onAppear {
            model.refreshQueue()
            model.refreshStorage()
        }
        // Live updates only while the popover is open; cancelled immediately on close.
        .task {
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { break }
                tick += 1
                model.refreshQueue()
                if tick % 3 == 0 {
                    model.refreshStorage()
                }
            }
        }
    }

    // MARK: - Hero Header

    private var heroHeader: some View {
        let badge = model.menuBarBadge
        let badgeColor = toneColor(badge.tone)

        return HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(badgeColor.opacity(0.14))
                    .frame(width: 38, height: 38)
                Image(systemName: badge.symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(badgeColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(headlineText)
                        .font(.system(size: 22, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Spacer(minLength: 4)
                    StatusPill(text: statusPill.text, tint: statusPill.tint)
                }
                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var headlineText: String {
        guard let bytes = model.localBytes else { return model.isScanning ? "Checking..." : "0 bytes" }
        return AppModel.byteText(bytes)
    }

    private var subtitleText: String {
        if case .unavailable(let message) = model.state { return message }
        if let p = model.dedupeProgress {
            return "Checking video \(p.done.formatted()) of \(p.total.formatted())..."
        }
        if let p = model.evictProgress {
            return "Checking \(p.done.formatted()) of \(p.total.formatted()) files..."
        }
        if model.isScanning {
            return model.filesScanned > 0
                ? "Scanning \(model.filesScanned.formatted()) files..."
                : "Scanning iCloud Drive..."
        }
        guard let stats = model.stats else { return "Checking iCloud Drive..." }
        if stats.localFileCount == 0 { return "Everything is safely in iCloud" }
        return "\(fileCountText(stats.localFileCount)) on this Mac"
    }

    private var statusPill: (text: String, tint: Color) {
        if case .blocked = model.state { return ("Paused", .orange) }
        if case .unavailable = model.state { return ("Offline", .red) }
        if model.isBusy { return ("Working", .accentColor) }
        if model.isDeduping { return ("Checking videos", .blue) }
        if model.isScanning { return ("Scanning", .secondary) }
        if let queued = model.queuedBytes, queued > 0 { return ("Downloading", .orange) }
        if let up = model.uploadProgress, !up.isEmpty {
            let pct = Int((up.fractionCompleted * 100).rounded())
            return ("Uploading \(pct)%", .blue)
        }
        if model.isUploadingNow { return ("Uploading", .blue) }
        if let stats = model.stats {
            if stats.localFileCount == 0 { return ("All clear", .green) }
            if stats.uploadStateKnown, stats.evictableFileCount > 0 { return ("Space to free", .orange) }
            if stats.uploadStateKnown { return ("All clear", .green) }
        }
        return (model.isWatching ? "Active" : "Starting", .secondary)
    }

    private func toneColor(_ tone: MenuBarTone) -> Color {
        switch tone {
        case .clear: .green
        case .uploading: .blue
        case .attention: .orange
        case .error: .red
        case .neutral: .secondary
        }
    }

    // MARK: - Live Transfer Card

    private var hasActiveTransfer: Bool {
        (model.uploadProgress?.isEmpty == false) || (model.queuedBytes != nil)
    }

    private var transferCard: some View {
        let tint: Color = (model.queuedBytes != nil && model.uploadProgress?.isEmpty != false) ? .orange : .blue
        return TintedCard(tint: tint) {
            if let up = model.uploadProgress, !up.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.blue)
                        Text("Uploading to iCloud")
                            .font(.caption.weight(.semibold))
                        Spacer(minLength: 8)
                        Text("\(Int((up.fractionCompleted * 100).rounded()))%")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.blue)
                            .contentTransition(.numericText())
                    }
                    ProgressBar(fraction: up.fractionCompleted, tint: .blue, height: 5)
                    HStack {
                        Text("\(AppModel.byteText(up.completedBytes)) of \(AppModel.byteText(up.totalBytes))")
                            .monospacedDigit()
                        Spacer(minLength: 6)
                        if model.watchdogEnabled {
                            Text("Auto-clears when done")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }

            if (model.uploadProgress?.isEmpty == false), model.queuedBytes != nil {
                Divider().opacity(0.35)
            }

            if let queued = model.queuedBytes {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("iCloud is downloading")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(AppModel.byteText(queued))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.orange)
                        .contentTransition(.numericText())
                    Button("Stop", action: model.cancelQueue)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(model.isBusy)
                }
            }
        }
    }

    // MARK: - On This Mac (Breakdown + Folders)

    private func localFilesCard(_ stats: DriveStats) -> some View {
        CardSection {
            if !stats.uploadStateKnown {
                Text("Click Free Up Space to see what can be cleared safely.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    if stats.evictableFileCount > 0 {
                        BreakdownRow(
                            tint: .green,
                            label: "Ready to free",
                            value: AppModel.byteText(stats.evictableBytes),
                            detail: fileCountText(stats.evictableFileCount),
                            footnote: nil
                        )
                    }
                    ForEach(stats.holds) { share in
                        BreakdownRow(
                            tint: holdTint(share.reason),
                            label: holdLabel(share.reason),
                            value: AppModel.byteText(share.bytes),
                            detail: fileCountText(share.count),
                            footnote: holdFootnote(share)
                        )
                    }
                }
            }

            if !stats.folders.isEmpty {
                Divider().opacity(0.35)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Folders on this Mac")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    let maxBytes = max(1, stats.folders.first?.bytes ?? 1)
                    ForEach(stats.folders.prefix(4)) { folder in
                        FolderRow(
                            name: folder.name,
                            bytes: AppModel.byteText(folder.bytes),
                            fraction: Double(folder.bytes) / Double(maxBytes),
                            isBusy: model.isBusy,
                            onReveal: { model.revealFolderInFinder(folder.name) },
                            onEvict: { model.evictFolder(folder.name) }
                        )
                    }
                }
            }
        }
    }

    private func holdTint(_ reason: HoldReason) -> Color {
        switch reason {
        case .uploading: .blue
        case .notUploaded, .inUse: .orange
        case .uploadFailed, .conflicted: .red
        case .keptLocal, .packageMember, .notEvictable: .secondary
        }
    }

    private func holdLabel(_ reason: HoldReason) -> String {
        switch reason {
        case .uploading: "Uploading"
        case .notUploaded: "Waiting to upload"
        case .uploadFailed: "Upload failed"
        case .conflicted: "Needs attention"
        case .inUse: "Open in another app"
        case .keptLocal: "Kept on Mac"
        case .packageMember: "App bundle"
        case .notEvictable: "Kept by iCloud"
        }
    }

    private func holdFootnote(_ share: HoldShare) -> String? {
        if let err = share.uploadError, !err.isEmpty { return err }
        guard share.reason.namesAreUseful, !share.examples.isEmpty else { return nil }
        let names = share.examples.joined(separator: ", ")
        return share.count > share.examples.count ? "\(names), ..." : names
    }

    // MARK: - Storage Card

    private func storageCard(_ g: StorageGauge) -> some View {
        CardSection {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: "laptopcomputer")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("This Mac")
                        .font(.caption.weight(.medium))
                    Spacer(minLength: 8)
                    Text("\(AppModel.byteText(g.diskFree)) free")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                    Text("of \(AppModel.byteText(g.diskTotal))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                SegmentedStorageBar(
                    usedFraction: g.diskUsedFraction,
                    purgeableFraction: g.diskTotal > 0 ? Double(g.diskPurgeable) / Double(g.diskTotal) : 0
                )
                if g.diskPurgeable >= 50_000_000 || !g.localSnapshots.isEmpty {
                    HStack(spacing: 8) {
                        if g.diskPurgeable >= 50_000_000 {
                            Text("+\(AppModel.byteText(g.diskPurgeable)) reclaimable")
                        }
                        if !g.localSnapshots.isEmpty {
                            let n = g.localSnapshots.count
                            Text(n == 1 ? "1 macOS snapshot" : "\(n) macOS snapshots")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
            }

            if let cloud = g.iCloudAvailable {
                Divider().opacity(0.35)
                HStack(spacing: 6) {
                    Image(systemName: "icloud")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("iCloud")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text("\(AppModel.byteText(cloud)) free")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                }
            }

            if let cacheBytes = model.cleanableClonedFilesBytes {
                Divider().opacity(0.35)
                HStack(spacing: 6) {
                    Circle().fill(Color.orange).frame(width: 6, height: 6)
                    Text("iCloud temp files")
                        .font(.caption)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(AppModel.byteText(cacheBytes))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Button("Clear", action: model.cleanClonedFiles)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(model.isBusy)
                }
            } else if model.clonedFilesAccessDenied {
                Divider().opacity(0.35)
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("iCloud temp files")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Button("Unlock", action: model.openFullDiskAccessSettings)
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        }
    }

    // MARK: - Primary Action

    private var actionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.isBusy || model.hasRemovableFiles {
                Button(action: model.startSweep) {
                    actionButtonLabel
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(model.isBusy)
            } else if let queued = model.queuedBytes {
                Button(action: model.cancelQueue) {
                    HStack(spacing: 6) {
                        Image(systemName: "stop.circle.fill")
                        Text("Stop \(AppModel.byteText(queued)) Download")
                    }
                    .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(model.isBusy)
            } else {
                Button(action: model.startSweep) {
                    HStack(spacing: 6) {
                        Image(systemName: (model.localBytes ?? 0) == 0 ? "checkmark.icloud" : "arrow.clockwise")
                        Text((model.localBytes ?? 0) == 0 ? "Everything in iCloud" : "Check Again")
                    }
                    .frame(maxWidth: .infinity)
                }
                .controlSize(.regular)
                .buttonStyle(.bordered)
                .disabled(model.isBusy)
            }

            if case .blocked(let message) = model.state {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let feedback = model.compactFeedback, !model.isBusy {
                Text(feedback)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            dedupeRow
        }
    }

    private var dedupeRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            if model.isDeduping {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    if let p = model.dedupeProgress, p.total > 0 {
                        Text("Checking video \(p.done.formatted()) of \(p.total.formatted())...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Text("Finding videos...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                if let p = model.dedupeProgress, p.total > 0 {
                    ProgressBar(fraction: Double(p.done) / Double(p.total), tint: .blue, height: 4)
                }
            } else {
                Button(action: model.pickAndDedupeFolder) {
                    HStack(spacing: 6) {
                        Image(systemName: "film.stack")
                        Text("Dedupe Videos in Folder...")
                    }
                    .frame(maxWidth: .infinity)
                }
                .controlSize(.regular)
                .buttonStyle(.bordered)
                .disabled(model.isBusy)

                if let outcome = model.lastDedupeOutcome {
                    Text(outcome.summary)
                        .font(.caption2)
                        .foregroundStyle(outcome.trashedCount > 0 ? .green : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.top, 2)
    }

    private var actionButtonLabel: some View {
        HStack(spacing: 6) {
            if model.isBusy {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "icloud.and.arrow.up")
            }
            Text(busyOrPrimaryTitle)
        }
        .frame(maxWidth: .infinity)
    }

    private var busyOrPrimaryTitle: String {
        if model.isBusy {
            if model.activeTrigger == .cancelQueue { return "Stopping downloads..." }
            if model.activeTrigger == .cleanCache { return "Clearing temp files..." }
            if let p = model.evictProgress { return "Checking \(p.done.formatted()) of \(p.total.formatted())..." }
            return "Freeing space..."
        }
        if let stats = model.stats, stats.uploadStateKnown, stats.evictableBytes > 0 {
            return "Free \(AppModel.byteText(stats.evictableBytes))"
        }
        return "Free Up Space"
    }

    // MARK: - Automation & Footer

    private var automationRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep Mac clean automatically")
                        .font(.caption.weight(.medium))
                    Text("Stops surprise downloads and clears files after upload.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Toggle("Keep Mac clean automatically", isOn: $model.watchdogEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remove duplicate videos")
                        .font(.caption.weight(.medium))
                    Text("Checks video quality and moves worse copies to Trash.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Toggle("Remove duplicate videos", isOn: $model.autoDedupeEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
        }
        .padding(.horizontal, 2)
    }

    private var footer: some View {
        HStack {
            Button(action: model.refresh) {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.link)
            .disabled(model.isBusy || model.isScanning)

            Spacer()
            if !model.appVersionText.isEmpty {
                Text(model.appVersionText)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()

            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.link)
        }
        .font(.caption)
        .padding(.horizontal, 2)
    }

    private func fileCountText(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count.formatted()) files"
    }
}

// MARK: - Components

private struct CardSection<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(.primary.opacity(0.075), lineWidth: 0.5)
        )
    }
}

private struct TintedCard<Content: View>: View {
    let tint: Color
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(tint.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(tint.opacity(0.22), lineWidth: 0.75)
        )
    }
}

private struct StatusPill: View {
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(text)
                .font(.caption2.weight(.medium))
                .monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(tint.opacity(0.14)))
        .foregroundStyle(tint == .secondary ? Color.secondary : tint)
    }
}

private struct BreakdownRow: View {
    let tint: Color
    let label: String
    let value: String
    let detail: String
    let footnote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(label).font(.caption).lineLimit(1)
                Spacer(minLength: 6)
                Text(value)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if let footnote, !footnote.isEmpty {
                Text(footnote)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, 13)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct FolderRow: View {
    let name: String
    let bytes: String
    let fraction: Double
    let isBusy: Bool
    let onReveal: () -> Void
    let onEvict: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Button(action: onReveal) {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary.opacity(0.8))
                        Text(name)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .buttonStyle(.plain)
                .help("Show \(name) in Finder")
                Spacer(minLength: 8)
                Text(bytes)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button(action: onEvict) {
                    Image(systemName: "icloud.slash")
                        .font(.caption2)
                        .foregroundStyle(isBusy ? .tertiary : .secondary)
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .help("Remove local copies in \(name) (keep in iCloud)")
                .accessibilityLabel("Remove local copies in \(name)")
            }
            ProgressBar(fraction: fraction, tint: .accentColor.opacity(0.45), height: 3.5)
        }
    }
}

private struct ProgressBar: View {
    let fraction: Double
    let tint: Color
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(tint)
                    .frame(width: max(3, geo.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: height)
    }
}

private struct SegmentedStorageBar: View {
    let usedFraction: Double
    let purgeableFraction: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let realUsed = min(1, max(0, usedFraction))
            let hardUsed = max(0, realUsed - min(realUsed, max(0, purgeableFraction)))
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                if realUsed > 0 {
                    Capsule()
                        .fill(Color.secondary.opacity(0.35))
                        .frame(width: max(3, w * realUsed))
                }
                if hardUsed > 0 {
                    Capsule()
                        .fill(realUsed > 0.9 ? Color.orange : Color.accentColor)
                        .frame(width: max(3, w * hardUsed))
                }
            }
        }
        .frame(height: 6)
    }
}
