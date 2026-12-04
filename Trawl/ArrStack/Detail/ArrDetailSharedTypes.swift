import SwiftUI

struct ArrDetailBadge: Identifiable {
    let id = UUID()
    let icon: String
    let label: String
    let color: Color
}

/// The inside of a badge pill: glyph, then label, `DesignConstants.Spacing.iconText`
/// apart.
///
/// Deliberately an `HStack` and not a `Label`. `Label` owns the gap between icon and
/// title and hands it out only through a `LabelStyle`, so every pill that wanted this
/// spacing had to remember to apply one - and the two pill styles in the app are
/// otherwise unrelated views. Owning the arrangement here means the next badge pill
/// gets it by using this, and a change to the spacing is one edit rather than a search
/// for every pill in the project.
///
/// Only the arrangement, the font and the truncation live here. The pill's background
/// belongs to whoever draws it: `TrawlEntityHeader` tints a capsule with the badge's
/// own colour, while `ArrDetailBadgeSection` sits over artwork and needs glass.
struct ArrDetailBadgeLabel: View {
    let badge: ArrDetailBadge

    var body: some View {
        HStack(spacing: DesignConstants.Spacing.iconText) {
            Image(systemName: badge.icon)
            Text(badge.label)
        }
        .font(.caption.weight(.semibold))
        .lineLimit(1)
    }
}

struct ArrDetailPendingQueueAction: Identifiable {
    let itemID: Int
    /// Queue IDs are local to each Arr server. Keep the source server with every
    /// destructive action so a same-ID row on another instance cannot be removed.
    let instanceID: UUID?
    let title: String
    let blocklist: Bool
    /// Search for another release once it's gone - the issue card's "Blocklist
    /// and Search". Needs the row itself to know what to search for.
    var searchAgain: ArrQueueItem? = nil
    var id: String { "\(instanceID?.uuidString ?? "unscoped")-\(itemID)-\(blocklist)" }
}

struct ArrBadgeContext {
    let queue: [ArrQueueItem]
    let isInLibrary: Bool
    let hasBazarr: Bool
    /// Unified subtitle coverage (works with or without Bazarr). `.unknown` hides the badge.
    var subtitleCoverage: SubtitleCoverage = .unknown
}

protocol BadgeRenderable {
    func detailBadges(context: ArrBadgeContext) -> [ArrDetailBadge]
}

// MARK: - Library-item conformances
// SonarrModels / RadarrModels are members of the widget / share extension targets,
// where `BadgeRenderable` (and `ArrDetailBadge`) aren't compiled. The conformances
// live here so those targets can still compile the model structs.

extension SonarrSeries: BadgeRenderable {
    func detailBadges(context: ArrBadgeContext) -> [ArrDetailBadge] {
        var badges: [ArrDetailBadge] = []
        let isContinuing = status == "continuing"

        badges.append(ArrDetailBadge(
            icon: isContinuing ? "play.circle.fill" : "checkmark.circle.fill",
            label: isContinuing ? "Continuing" : (status?.capitalized ?? "Unknown"),
            color: isContinuing ? .green : .indigo
        ))

        if let certification, !certification.isEmpty {
            badges.append(ArrDetailBadge(icon: "shield", label: certification, color: .yellow))
        }

        if context.isInLibrary && monitored == true {
            badges.append(ArrDetailBadge(icon: "bookmark.fill", label: "Monitored", color: .blue))
        }

        let seriesQueue = context.queue.filter { $0.seriesId == id }
        if !seriesQueue.isEmpty {
            let issues = seriesQueue.filter { $0.isImportIssueQueueItem }.count
            let downloading = seriesQueue.filter { $0.isDownloadingQueueItem }.count
            let total = seriesQueue.count

            if issues > 0 {
                badges.append(ArrDetailBadge(
                    icon: "exclamationmark.triangle.fill",
                    label: issues == total
                        ? "\(total) Import Issue\(total == 1 ? "" : "s")"
                        : "\(issues) Import Issue\(issues == 1 ? "" : "s")",
                    color: .orange
                ))
            } else if downloading > 0 {
                badges.append(ArrDetailBadge(
                    icon: "arrow.down.circle.fill",
                    label: downloading == total ? "\(total) Downloading" : "\(downloading) of \(total) Downloading",
                    color: .purple
                ))
            } else {
                let queueStatus = seriesQueue.first?.status?.capitalized ?? "In Queue"
                badges.append(ArrDetailBadge(
                    icon: "clock.arrow.circlepath",
                    label: total == 1 ? queueStatus : "\(total) \(queueStatus)",
                    color: .purple
                ))
            }
        }

        if context.subtitleCoverage.hasIndicator {
            badges.append(ArrDetailBadge(
                icon: "captions.bubble.fill",
                label: context.subtitleCoverage.badgeLabel,
                color: context.subtitleCoverage.badgeColor
            ))
        }

        return badges
    }
}

extension RadarrMovie: BadgeRenderable {
    func detailBadges(context: ArrBadgeContext) -> [ArrDetailBadge] {
        var badges: [ArrDetailBadge] = []
        let hasFile = self.hasFile == true

        badges.append(ArrDetailBadge(
            icon: hasFile ? "checkmark.circle.fill" : "clock",
            label: displayStatus,
            color: hasFile ? .green : .orange
        ))

        if let cert = certification, !cert.isEmpty {
            badges.append(ArrDetailBadge(icon: "shield", label: cert, color: .yellow))
        }

        if context.isInLibrary && monitored == true {
            badges.append(ArrDetailBadge(icon: "bookmark.fill", label: "Monitored", color: .blue))
        }

        if let q = context.queue.first(where: { $0.movieId == id }) {
            let isIssue = q.isImportIssueQueueItem
            let isDownloading = q.isDownloadingQueueItem
            badges.append(ArrDetailBadge(
                icon: isIssue ? "exclamationmark.triangle.fill" : (isDownloading ? "arrow.down.circle.fill" : "clock.arrow.circlepath"),
                label: isIssue ? "Import Issue" : (q.status?.capitalized ?? "Downloading"),
                color: isIssue ? .orange : .purple
            ))
        }

        if context.subtitleCoverage.hasIndicator {
            badges.append(ArrDetailBadge(
                icon: "captions.bubble.fill",
                label: context.subtitleCoverage.badgeLabel,
                color: context.subtitleCoverage.badgeColor
            ))
        }

        return badges
    }
}
