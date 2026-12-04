import SwiftUI

// MARK: - Helpers

func arrDetailLinkedTorrent(for downloadId: String?, in torrents: [String: Torrent]) -> Torrent? {
    guard let downloadId, !downloadId.isEmpty else { return nil }
    let normalized = downloadId.lowercased()
    if let direct = torrents[downloadId] { return direct }
    if let normalizedMatch = torrents[normalized] { return normalizedMatch }
    return torrents.first { $0.key.caseInsensitiveCompare(downloadId) == .orderedSame }?.value
}

/// Usenet counterpart to `arrDetailLinkedTorrent`. Arr stores SABnzbd's `nzo_id`
/// in `downloadId`, but the two servers disagree on casing, so match the way
/// `DownloadsViewModel` does.
func arrDetailLinkedSABJob(for downloadId: String?, in jobs: [SABnzbdJob]) -> SABnzbdJob? {
    guard let downloadId = downloadId?.trimmingCharacters(in: .whitespacesAndNewlines),
          !downloadId.isEmpty else { return nil }
    return jobs.first { $0.id.caseInsensitiveCompare(downloadId) == .orderedSame }
}

/// Arr queue records already identify torrent downloads by their qBittorrent hash.
/// This permits an immediate Downloads handoff before the qBittorrent poll fills in
/// the richer live torrent model.
func arrDetailDownloadSelection(for item: ArrQueueItem) -> DownloadDetailSelection? {
    guard item.protocol_?.caseInsensitiveCompare("torrent") == .orderedSame,
          let downloadID = item.downloadId,
          !downloadID.isEmpty else {
        return nil
    }
    return .torrent(hash: downloadID)
}

/// Queue jobs, post-processing history entries, and terminal history entries - a
/// grab can be sitting in any of the three while Arr still lists it in the queue.
func arrDetailSABJobs(from serviceManager: SABnzbdServiceManager?) -> [SABnzbdJob] {
    guard let serviceManager else { return [] }
    return serviceManager.activeJobs + serviceManager.historyJobs
}

func arrDetailFormattedETA(for torrent: Torrent) -> String? {
    guard torrent.eta > 0, torrent.eta < 8_640_000 else { return nil }
    let hours = torrent.eta / 3600
    let minutes = (torrent.eta % 3600) / 60
    let seconds = torrent.eta % 60
    if hours > 0 {
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    } else {
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

/// SABnzbd already hands us a preformatted `H:MM:SS` string; it just reports a
/// run of zeroes for anything that is not actively downloading.
func arrDetailFormattedETA(for job: SABnzbdJob) -> String? {
    guard let timeRemaining = job.timeRemaining?.trimmingCharacters(in: .whitespacesAndNewlines),
          !timeRemaining.isEmpty else { return nil }
    let isZero = timeRemaining.split(separator: ":").allSatisfy { Int($0) == 0 }
    return isZero ? nil : timeRemaining
}

func arrDetailIsActiveQueueItem(
    _ item: ArrQueueItem,
    linkedTorrent: Torrent?,
    linkedSABJob: SABnzbdJob? = nil
) -> Bool {
    if let torrent = linkedTorrent {
        return torrent.state.filterCategory == .downloading
    }
    if let job = linkedSABJob {
        // `isActive` also covers queued/paused/post-processing so a Usenet grab
        // never falls out of both the download and the import-issue card.
        return job.normalizedStatus.isActive
    }
    return item.isDownloadingQueueItem
}

/// Returns the queue rows belonging to one blended library title.
///
/// A Radarr or Sonarr library ID is only unique inside its issuing server. The
/// pair can both have an item `211`, so filtering the merged queue on that bare
/// integer leaks one title's download card onto the other title. Keep the
/// server alongside the ID while matching, then drop the wrapper only after the
/// row has been proven to belong to this entry.
///
/// `fallbackLibraryID` supports legacy/unpaired detail entry points that have
/// no merged entry yet. It deliberately cannot claim a row from a named pair:
/// without an entry there is no server address to compare.
func arrDetailQueueItems<Item: ArrMergeableLibraryItem>(
    for entry: ArrLibraryEntry<Item>?,
    fallbackLibraryID: Int?,
    fallbackInstanceID: UUID? = nil,
    queueRecords: [ArrInstanced<ArrQueueItem>],
    libraryID: KeyPath<ArrQueueItem, Int?>
) -> [ArrInstanced<ArrQueueItem>] {
    if let entry {
        let addresses = Set(entry.copies.compactMap { copy in
            copy.instanceID.map { "\($0.uuidString):\(copy.id)" }
        })
        if !addresses.isEmpty {
            return queueRecords
                .filter { record in
                    guard let id = record.value[keyPath: libraryID] else { return false }
                    return addresses.contains("\(record.instance.id.uuidString):\(id)")
                }
                .sorted { $0.value.progress > $1.value.progress }
        }
    }

    guard let fallbackLibraryID else { return [] }
    // Legacy deep links can name the issuing server even before the library
    // refresh has rebuilt its merged entry. Keep that address through the
    // fallback rather than matching the other server's same numeric ID.
    if let fallbackInstanceID {
        return queueRecords
            .filter { record in
                record.instance.id == fallbackInstanceID
                    && record.value[keyPath: libraryID] == fallbackLibraryID
            }
            .sorted { $0.value.progress > $1.value.progress }
    }
    // A discover result has no library-server address. With a pair configured,
    // showing either same-ID queue row would be a plausible but wrong card.
    // Wait for the normal library resolution to provide provenance instead.
    guard Set(queueRecords.map(\.instance.id)).count <= 1 else { return [] }
    return queueRecords
        .filter { $0.value[keyPath: libraryID] == fallbackLibraryID }
        .sorted { $0.value.progress > $1.value.progress }
}

/// Matches the chip styling `ArrInfoRowView` uses for release metadata.
@ViewBuilder
private func arrDetailInfoChip(_ label: String, color: Color, isProminent: Bool = false) -> some View {
    Text(label)
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(color.opacity(isProminent ? 0.22 : 0.1))
        .clipShape(Capsule())
}

@ViewBuilder
private func arrDetailIssueActionIcon(systemName: String, tint: Color) -> some View {
    Image(systemName: systemName)
        .font(.caption.weight(.semibold))
        .foregroundStyle(tint)
        .padding(8)
        .glassEffect(.regular.interactive(), in: Circle())
}

// MARK: - Queue card

struct ArrDetailQueueCard<Row: View>: View {
    @Environment(\.selectDownload) private var selectDownload
    let items: [ArrInstanced<ArrQueueItem>]
    private let rowContent: (ArrInstanced<ArrQueueItem>) -> Row
    @State private var isExpanded = false

    init(items: [ArrInstanced<ArrQueueItem>], @ViewBuilder rowContent: @escaping (ArrInstanced<ArrQueueItem>) -> Row) {
        self.items = items
        self.rowContent = rowContent
    }

    var body: some View {
        let directDownloadSelection = items.count == 1
            ? arrDetailDownloadSelection(for: items[0].value)
            : nil
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if let directDownloadSelection,
                   let selectDownload {
                    selectDownload(directDownloadSelection)
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Label(
                            items.count == 1 ? "Current Download" : "Current Downloads",
                            systemImage: "arrow.down.circle"
                        )
                        .font(.headline)
                        .foregroundStyle(.white)
                        Text("\(items.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: directDownloadSelection != nil && selectDownload != nil
                          ? "chevron.right"
                          : (isExpanded ? "chevron.up" : "chevron.down"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, isExpanded ? 8 : 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    rowContent(item)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    if index < items.count - 1 {
                        Divider().padding(.leading, 16)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }
}

// MARK: - Import issues card

struct ArrDetailImportIssuesCard<Row: View>: View {
    let items: [ArrInstanced<ArrQueueItem>]
    private let rowContent: (ArrInstanced<ArrQueueItem>) -> Row
    @State private var isExpanded: Bool

    /// - Parameter initiallyExpanded: Opens the card on first appearance, for an
    ///   entry point that came here *to* resolve an import issue - scrolling someone
    ///   to a closed disclosure makes them tap again for the thing they asked for.
    ///   Strictly the initial value: the card is built the moment the queue reports
    ///   its first issue, so this is read once, and collapsing it afterwards sticks.
    init(
        items: [ArrInstanced<ArrQueueItem>],
        initiallyExpanded: Bool = false,
        @ViewBuilder rowContent: @escaping (ArrInstanced<ArrQueueItem>) -> Row
    ) {
        self.items = items
        self.rowContent = rowContent
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Label(
                            items.count == 1 ? "Import Issue" : "Import Issues",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.headline)
                        .foregroundStyle(.white)
                        Text("\(items.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, isExpanded ? 8 : 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    rowContent(item)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    if index < items.count - 1 {
                        Divider().padding(.leading, 16)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// Opens a download from a detail screen's queue card.
///
/// In the sidebar layout (Mac, regular-width iPad) the Downloads tab is still a
/// place the user can see, so opening a download means selecting it there rather
/// than stacking a torrent on top of the film they tapped it from. On iPhone
/// there is no such column and the push is the only sensible move, so
/// `selectDownload` is nil and this falls back to a `NavigationLink`.
struct ArrDetailDownloadLink<Label: View, Destination: View>: View {
    @Environment(\.selectDownload) private var selectDownload
    let selection: DownloadDetailSelection
    @ViewBuilder let destination: () -> Destination
    @ViewBuilder let label: () -> Label

    var body: some View {
        if let selectDownload {
            Button { selectDownload(selection) } label: { label() }
                .buttonStyle(.plain)
        } else {
            NavigationLink { destination() } label: { label() }
                .buttonStyle(.plain)
        }
    }
}

// MARK: - Queue item row

struct ArrDetailQueueItemRow: View {
    @Environment(SyncService.self) private var syncService
    /// Optional: movie/series detail is also reachable from search and the Bazarr
    /// browser, which do not inject the SABnzbd manager.
    @Environment(SABnzbdServiceManager.self) private var sabnzbdServiceManager: SABnzbdServiceManager?
    let item: ArrQueueItem
    let instanceID: UUID?
    var isRemoving = false
    var onSetPendingAction: ((ArrDetailPendingQueueAction) -> Void)?

    private var linkedTorrent: Torrent? {
        arrDetailLinkedTorrent(for: item.downloadId, in: syncService.torrents)
    }

    private var linkedSABJob: SABnzbdJob? {
        arrDetailLinkedSABJob(for: item.downloadId, in: arrDetailSABJobs(from: sabnzbdServiceManager))
    }

    var body: some View {
        let torrent = linkedTorrent
        let sabJob = torrent == nil ? linkedSABJob : nil
        let progress = torrent?.progress ?? sabJob?.progress ?? item.progress
        let percent = Int(progress * 100)
        let primaryStatus = torrent?.state.displayName
            ?? sabJob?.normalizedStatus.displayName
            ?? item.trackedDownloadState
            ?? item.status
            ?? "queued"
        let title = torrent?.name ?? sabJob?.name ?? item.title ?? "Download"
        let etaText = torrent.flatMap(arrDetailFormattedETA(for:))
            ?? sabJob.flatMap(arrDetailFormattedETA(for:))
            ?? item.timeleft

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(3)
                    Text(primaryStatus.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression).capitalized)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 6) {
                    if let downloadClient = item.downloadClient, !downloadClient.isEmpty {
                        Text(downloadClient)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                    }
                    if let qualityName = item.qualityName {
                        arrDetailInfoChip(qualityName, color: .primary)
                    }
                }
            }

            ProgressView(value: progress)
                .tint(progressTint(torrent: torrent, sabJob: sabJob))

            HStack(spacing: 12) {
                Text("\(percent)%")
                if let sizeSummary = sizeSummary(torrent: torrent, sabJob: sabJob) {
                    Text("·")
                    Text(sizeSummary)
                }
                if let etaText, !etaText.isEmpty {
                    Text("·")
                    Text("ETA \(etaText)")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let onSetPendingAction {
                HStack(spacing: 10) {
                    Button {
                        onSetPendingAction(ArrDetailPendingQueueAction(
                            itemID: item.id,
                            instanceID: instanceID,
                            title: title,
                            blocklist: false
                        ))
                    } label: {
                        Label("Remove", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)

                    if item.canBeBlocklisted {
                        Button {
                            onSetPendingAction(ArrDetailPendingQueueAction(
                                itemID: item.id,
                                instanceID: instanceID,
                                title: title,
                                blocklist: true
                            ))
                        } label: {
                            Label("Blocklist", systemImage: "hand.raised.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    }
                }
                .font(.caption.weight(.semibold))
                .disabled(isRemoving)
            }

            if let t = torrent {
                ArrDetailDownloadLink(selection: .torrent(hash: t.hash)) {
                    TorrentDetailView(torrentHash: t.hash)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle.fill")
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("View Live Torrent")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text(t.state.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if t.dlspeed > 0 {
                            Label(ByteFormatter.formatSpeed(bytesPerSecond: t.dlspeed), systemImage: "arrow.down")
                                .font(.caption)
                                .foregroundStyle(.blue)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 12))
                }
            } else if item.protocol_?.caseInsensitiveCompare("torrent") == .orderedSame,
                      let downloadID = item.downloadId,
                      !downloadID.isEmpty {
                // Arr has already told us this is a torrent, even if qBittorrent's
                // independent poll has not completed yet. Make the handoff usable
                // immediately; the Downloads tab owns the eventual live lookup.
                ArrDetailDownloadLink(selection: .torrent(hash: downloadID)) {
                    TorrentDetailView(torrentHash: downloadID)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle.fill")
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("View Torrent")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text("Open in Downloads")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 12))
                }
            } else if let job = sabJob {
                ArrDetailSABJobPanel(job: job)
            } else if let outputPath = item.outputPath, !outputPath.isEmpty {
                LabeledContent("Destination") {
                    Text(outputPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
            }

            if let messages = item.statusMessages?.compactMap(\.messages).flatMap({ $0 }),
               let message = messages.first(where: { !$0.isEmpty }),
               !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
        }
    }

    private func progressTint(torrent: Torrent?, sabJob: SABnzbdJob?) -> Color {
        if torrent != nil { return .blue }
        if let sabJob { return sabJob.normalizedStatus.color }
        return .orange
    }

    private func sizeSummary(torrent: Torrent?, sabJob: SABnzbdJob?) -> String? {
        if let torrent, torrent.totalSize > 0 {
            let downloaded = max(0, torrent.totalSize - torrent.amountLeft)
            return "\(ByteFormatter.format(bytes: downloaded)) / \(ByteFormatter.format(bytes: torrent.totalSize))"
        }
        if let sabJob {
            return sabJob.downloadedSizeSummary
        }
        guard let total = item.size else { return nil }
        let downloaded = Int64(max(0, total - (item.sizeleft ?? total)))
        return "\(ByteFormatter.format(bytes: downloaded)) / \(ByteFormatter.format(bytes: Int64(total)))"
    }
}

// MARK: - SABnzbd job panel

/// Live SABnzbd status for a Usenet-backed queue item. The inline summary is
/// kept - it is the at-a-glance parity for the torrent card's speed line - and
/// the whole panel now also pushes `SABnzbdJobDetailView`, so Usenet grabs get
/// the same "there is more behind this" affordance torrents have. The link is
/// only offered when the SABnzbd manager is actually in the environment, since
/// movie/series detail is also reachable from screens that do not inject it.
struct ArrDetailSABJobPanel: View {
    @Environment(SABnzbdServiceManager.self) private var sabnzbdServiceManager: SABnzbdServiceManager?
    /// Selecting in the Downloads tab needs no manager of its own - that tab has
    /// one - so the panel is tappable in the sidebar layout either way.
    @Environment(\.selectDownload) private var selectDownload
    let job: SABnzbdJob

    var body: some View {
        if selectDownload != nil || sabnzbdServiceManager != nil {
            ArrDetailDownloadLink(selection: .sabJob(id: job.id, name: job.name)) {
                if let sabnzbdServiceManager {
                    SABnzbdJobDetailView(jobID: job.id, fallbackName: job.name)
                        .environment(sabnzbdServiceManager)
                }
            } label: {
                panel(showsChevron: true)
                    .contentShape(Rectangle())
            }
        } else {
            panel(showsChevron: false)
        }
    }

    @ViewBuilder
    private func panel(showsChevron: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: job.normalizedStatus.systemImage)
                    .foregroundStyle(job.normalizedStatus.color)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SABnzbd")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(job.normalizedStatus.displayName)
                        .font(.caption)
                        .foregroundStyle(job.normalizedStatus.color)
                }
                Spacer()
                if let timeRemaining = arrDetailFormattedETA(for: job) {
                    Label(timeRemaining, systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(spacing: 6) {
                arrDetailInfoChip("\(Int(job.progress * 100))%", color: job.normalizedStatus.color, isProminent: true)
                arrDetailInfoChip(job.downloadedSizeSummary, color: .secondary)
                if let category = job.category, !category.isEmpty {
                    arrDetailInfoChip(category, color: .primary)
                }
            }

            if let failureMessage = job.failureMessage, !failureMessage.isEmpty {
                Text(failureMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Queue issue row

struct ArrDetailQueueIssueRow: View {
    @Environment(SyncService.self) private var syncService
    /// Optional for the same reason as `ArrDetailQueueItemRow`.
    @Environment(SABnzbdServiceManager.self) private var sabnzbdServiceManager: SABnzbdServiceManager?

    let item: ArrQueueItem
    let instanceID: UUID?
    let rootFolderPath: String?
    let service: ArrServiceType
    let libraryItemID: Int?
    /// "Series" or "Movie" - used in the menu and accessibility labels.
    let editNoun: String
    let isRemoving: Bool
    let isInLibrary: Bool
    let onEdit: () -> Void
    let onSetResolution: (ArrQueueImportIssueResolution) -> Void
    let onSetPendingAction: (ArrDetailPendingQueueAction) -> Void
    let onCheckAgain: () -> Void

    private var linkedTorrent: Torrent? {
        arrDetailLinkedTorrent(for: item.downloadId, in: syncService.torrents)
    }

    private var linkedSABJob: SABnzbdJob? {
        arrDetailLinkedSABJob(for: item.downloadId, in: arrDetailSABJobs(from: sabnzbdServiceManager))
    }

    private var messages: [String] { ImportIssueTriage.messages(of: item) }

    private var cause: ImportIssueCause {
        ImportIssueTriage.cause(messages: messages, trackedDownloadState: item.trackedDownloadState)
    }

    private var importPath: String? {
        item.outputPath.flatMap { $0.isEmpty ? nil : $0 }
    }

    private var primaryFix: ImportIssueCardFix? {
        ImportIssueCardFix.primary(for: cause, hasImportPath: importPath != nil, canBlocklist: item.canBeBlocklisted)
    }

    /// Led by what went wrong in plain words and the one fix for it, with every
    /// other action in a menu - the same causes and fixes as Issues. The raw
    /// message stays, smaller, for when the plain reading isn't enough.
    var body: some View {
        let torrent = linkedTorrent
        let sabJob = torrent == nil ? linkedSABJob : nil
        let releaseName = torrent?.name ?? sabJob?.name ?? item.title ?? "Queue Item"
        let said = item.primaryStatusMessage ?? sabJob?.failureMessage

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: cause.systemImage)
                    .font(.title3)
                    .foregroundStyle(.orange)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(cause.title)
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text(cause.detailExplanation(service: service.displayName))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)

            VStack(alignment: .leading, spacing: 4) {
                Text(releaseName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(3)
                if let said {
                    // The message on its own line, verbatim: it is what the person
                    // would search for, and what the import-issue journey finds.
                    Text("\(service.displayName) said")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 2)
                    Text(said)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
            }

            // Where the files are and where they should go is what a path problem
            // is about; for every other cause it was noise.
            if cause == .path {
                if let rootFolder = rootFolderPath, !rootFolder.isEmpty {
                    pathRow("Library Root", rootFolder)
                }
                if let importPath {
                    pathRow("Import From", importPath)
                }
            }

            HStack(spacing: 10) {
                if let primaryFix {
                    Button { perform(primaryFix, title: releaseName) } label: {
                        Label(primaryFix.title, systemImage: primaryFix.systemImage)
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(primaryFix == .remove ? .red : .orange)
                    .accessibilityIdentifier("import-issue-primary-fix")
                }
                moreMenu(title: releaseName)
            }
            .disabled(isRemoving)

            if let t = torrent {
                NavigationLink {
                    TorrentDetailView(torrentHash: t.hash)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle.fill")
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("View Torrent")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text(t.state.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            } else if let job = sabJob {
                ArrDetailSABJobPanel(job: job)
            }
        }
    }

    private func pathRow(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(value)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// Every action the lead button isn't, so nothing the old icons offered is lost.
    private func moreMenu(title: String) -> some View {
        Menu {
            if importPath != nil, primaryFix != .manualImport {
                Button(ImportIssueCardFix.manualImport.title, systemImage: ImportIssueCardFix.manualImport.systemImage) {
                    perform(.manualImport, title: title)
                }
            }
            if primaryFix != .checkAgain {
                Button(ImportIssueCardFix.checkAgain.title, systemImage: ImportIssueCardFix.checkAgain.systemImage) {
                    perform(.checkAgain, title: title)
                }
            }
            if isInLibrary {
                Button("Edit \(editNoun)", systemImage: "slider.horizontal.3") { onEdit() }
            }
            Divider()
            if item.canBeBlocklisted, primaryFix != .blocklistAndSearch {
                Button(ImportIssueCardFix.blocklistAndSearch.title, systemImage: ImportIssueCardFix.blocklistAndSearch.systemImage) {
                    perform(.blocklistAndSearch, title: title)
                }
            }
            if primaryFix != .remove {
                Button(ImportIssueCardFix.remove.title, systemImage: ImportIssueCardFix.remove.systemImage, role: .destructive) {
                    perform(.remove, title: title)
                }
            }
        } label: {
            // With no lead fix the menu is the only control, so it says what it is.
            if primaryFix == nil {
                Label("Actions", systemImage: "ellipsis.circle")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            } else {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 28, height: 28)
            }
        }
        .buttonStyle(.glass)
        .accessibilityLabel("More Actions")
    }

    private func perform(_ fix: ImportIssueCardFix, title: String) {
        switch fix {
        case .manualImport:
            guard let importPath else { return }
            let status = (item.trackedDownloadState ?? item.status ?? "Issue")
                .replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
                .capitalized
            onSetResolution(ArrQueueImportIssueResolution(
                id: item.id,
                path: importPath,
                service: service,
                libraryItemID: libraryItemID,
                title: title,
                status: status,
                message: item.primaryStatusMessage ?? cause.title,
                rootFolder: rootFolderPath
            ))
        case .checkAgain:
            onCheckAgain()
        case .remove:
            onSetPendingAction(ArrDetailPendingQueueAction(itemID: item.id, instanceID: instanceID, title: title, blocklist: false))
        case .blocklistAndSearch:
            onSetPendingAction(ArrDetailPendingQueueAction(
                itemID: item.id, instanceID: instanceID, title: title, blocklist: true, searchAgain: item
            ))
        }
    }
}
