import SwiftUI

/// Why a download needs fixing, read from what Sonarr or Radarr said about it.
///
/// The Issues list used to be one row per download: open each, read the service's
/// message, work out what it means, pick an action. Across a backlog those messages
/// fall into a handful of causes with one fix each, so Issues groups by cause and
/// offers that fix once per group. Ordered by how much one fix clears: a path
/// problem first, because a single setting usually causes every download below it.
nonisolated enum ImportIssueCause: String, CaseIterable, Identifiable, Sendable {
    case path
    case alreadyHave
    case badRelease
    case deadDownload
    case cantMatch
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .path: "Can’t reach the download folder"
        case .alreadyHave: "Already in your library"
        case .badRelease: "Bad release"
        case .deadDownload: "Download failed"
        case .cantMatch: "Couldn’t tell what this is"
        case .other: "Something else"
        }
    }

    /// One line on what happened and what the fix does.
    var explanation: String {
        switch self {
        case .path:
            "Sonarr or Radarr can’t find the files where the download client says it saved them. Usually a remote path mapping or a permission."
        case .alreadyHave:
            "Not an upgrade on what you already have. Removing deletes the download, not your library."
        case .badRelease:
            "Files are missing, or it holds only a sample or archive. Blocklisting stops the same release being grabbed again."
        case .deadDownload:
            "The download never finished. Blocklisting lets the next search pick a different release."
        case .cantMatch:
            "The file didn’t match a series or film. Pick the title for each in Manual Import."
        case .other:
            "Trawl doesn’t recognise these messages. Open each one to see what Sonarr or Radarr said."
        }
    }

    /// The same advice for one download rather than a group, naming the service
    /// that reported it. Read on the issue card and on the download's own screen.
    func detailExplanation(service: String) -> String {
        switch self {
        case .path:
            "\(service) can’t see the files where the download client saved them. Usually a remote path mapping or a permission - fix that, then check again."
        case .alreadyHave:
            "Not an upgrade on the file you already have. Removing deletes the download, not your library."
        case .badRelease:
            "Files are missing, or it’s only a sample or archive. Blocklisting stops it being grabbed again and searches for another."
        case .deadDownload:
            "The download never finished. Blocklisting lets the next search pick a different release."
        case .cantMatch:
            "\(service) couldn’t match the file to a title. Pick it in Manual Import, then tap Import."
        case .other:
            "Trawl doesn’t recognise this message. Read what \(service) said below."
        }
    }

    var systemImage: String {
        switch self {
        case .path: "folder.badge.questionmark"
        case .alreadyHave: "checkmark.circle"
        case .badRelease: "xmark.octagon"
        case .deadDownload: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90"
        case .cantMatch: "questionmark.circle"
        case .other: "ellipsis.circle"
        }
    }

    var fix: ImportIssueFix {
        switch self {
        case .path: .checkAgain
        case .alreadyHave: .remove
        case .badRelease, .deadDownload: .blocklistAndSearch
        case .cantMatch, .other: .none
        }
    }

    /// Sorts the groups: lower first.
    var priority: Int {
        switch self {
        case .path: 0
        case .alreadyHave: 1
        case .badRelease: 2
        case .deadDownload: 3
        case .cantMatch: 4
        case .other: 5
        }
    }
}

nonisolated enum ImportIssueFix: Sendable, Equatable {
    /// Ask the services to look at their finished downloads again - after a path
    /// mapping or permission is fixed, the imports go through on their own.
    case checkAgain
    /// Remove from the queue and the download client.
    case remove
    /// Remove, blocklist the release, and search for another.
    case blocklistAndSearch
    case none

    /// Destructive fixes wait out an undo window before anything is sent.
    var isDestructive: Bool { self == .remove || self == .blocklistAndSearch }
}

/// What a group fix actually did.
///
/// A removal counts what the server accepted. Check Again is different: the server
/// accepting the request says nothing about whether the import worked, so it is
/// judged by re-reading the queue once the server has finished.
nonisolated struct ImportIssueFixResult: Equatable, Sendable {
    var attempted: Int
    /// Removals the server accepted.
    var fixed = 0
    var firstError: String?
    /// Check Again: gone from the queue, so the import went through.
    var imported = 0
    /// Check Again: still listed, but no longer for the same reason.
    var otherProblem = 0
    /// Check Again: still listed with the same problem.
    var stillStuck = 0

    @MainActor mutating func recordCheckAgain(
        _ targets: [(item: ArrQueueItem, source: ArrServiceType, instance: ArrInstanceRef?)],
        against queue: [ArrInstanced<ArrQueueItem>],
        cause: ImportIssueCause
    ) {
        for target in targets {
            let current = queue.first { record in
                record.value.id == target.item.id
                    && record.instance.serviceType == target.source
                    && (target.instance.map { $0.id == record.instance.id } ?? true)
            }
            guard let current else {
                imported += 1
                continue
            }
            let row = DownloadListItem.arrQueue(
                item: current.value, source: target.source, linkedTorrent: nil, linkedSABJob: nil, instance: current.instance
            )
            if current.value.isImportIssueQueueItem, ImportIssueGroup.cause(of: row) == cause {
                stillStuck += 1
            } else {
                otherProblem += 1
            }
        }
    }
}

nonisolated enum ImportIssueTriage {
    /// The cause behind a queue record's messages.
    ///
    /// Keyword matching rather than exact strings: Sonarr and Radarr word these
    /// differently and change the wording between versions. The phrases are taken
    /// from their source (Sonarr 4.0.16, Radarr develop, November 2026) and checked
    /// against a live Sonarr 4.0.20 and Radarr 7.0.3; anything unmatched falls to
    /// `.other`, which keeps the per-row view rather than guessing. Order matters:
    /// several messages say "failed" or "existing" about a problem that isn't
    /// a dead download or a duplicate.
    static func cause(messages: [String], trackedDownloadState: String?) -> ImportIssueCause {
        let text = messages.joined(separator: " ").lowercased()
        func mentions(_ phrases: [String]) -> Bool { phrases.contains { text.contains($0) } }

        // Waiting on something that clears by itself: not a cause with a fix.
        if mentions(["still being unpacked", "locked file", "recently aired", "thexem"]) {
            return .other
        }
        // "No files found are eligible for import in <path>" is what a live Sonarr
        // and Radarr report when they can't see the client's folder - the usual
        // Docker path mismatch - not just when a release holds no video. It reads
        // as a path problem so its fix is Check Again, never a blocklist.
        if mentions([
            "path does not exist", "not accessible", "not a valid local path", "remote path",
            "does not appear to exist inside the container", "no files found are eligible",
            "access to the path", "permission", "unauthorizedaccess", "directory does not exist",
            "root folder missing", "recycle bin"
        ]) {
            return .path
        }
        if mentions([
            "not an upgrade", "not a quality revision upgrade", "already imported", "already been imported",
            "same filesize", "same file size", "existing file", "file on disk contains more",
            "already exists", "not a custom format upgrade"
        ]) {
            return .alreadyHave
        }
        if mentions([
            "unknown series", "unknown movie", "unable to parse", "matched to series by id",
            "matched to movie by id", "automatic import is not possible", "manual import required",
            "manually import", "unable to identify", "unexpected considering", "title mismatch",
            "unable to find series", "unable to match movie", "found multiple", "not linked to any"
        ]) {
            return .cantMatch
        }
        if mentions([
            "sample", "no video files", "rar file", "rar archive", ".rar", "executable", "dangerous",
            "invalid video file", "no audio tracks", "not found in the grabbed release",
            "expected in this release", "missing episodes", "partial season", "split into multiple files",
            "multi-part"
        ]) {
            return .badRelease
        }
        let state = trackedDownloadState?.lowercased() ?? ""
        // Not bare "failed": "Failed to import episode" is an import problem.
        if state == "failedpending" || mentions([
            "download failed", "download has failed", "missing from download client", "stalled", "no connections"
        ]) {
            return .deadDownload
        }
        return .other
    }

    /// The messages only, not their titles: a title is usually the file being
    /// imported, and a release name like "…rarbg…" would read as a cause. The
    /// client's own error rides along: Sonarr and Radarr leave `statusMessages`
    /// empty for a stalled or errored download.
    static func messages(of item: ArrQueueItem) -> [String] {
        var result: [String] = []
        for statusMessage in item.statusMessages ?? [] {
            result.append(contentsOf: statusMessage.messages ?? [])
        }
        if let errorMessage = item.errorMessage { result.append(errorMessage) }
        return result
    }
}

/// One cause and the downloads it covers.
struct ImportIssueGroup: Identifiable {
    let cause: ImportIssueCause
    let items: [DownloadListItem]

    var id: String { cause.rawValue }

    /// The *arr queue rows the group's fix can act on. Errored torrents and failed
    /// SABnzbd jobs with no *arr record have nothing to blocklist or re-check, so
    /// they stay as rows to open.
    var fixableQueueItems: [(item: ArrQueueItem, source: ArrServiceType, instance: ArrInstanceRef?)] {
        items.compactMap {
            guard case .arrQueue(let item, let source, _, _, let instance) = $0 else { return nil }
            return (item, source, instance)
        }
    }

    static func cause(of item: DownloadListItem) -> ImportIssueCause {
        switch item {
        case .arrQueue(let queueItem, _, _, _, _):
            ImportIssueTriage.cause(
                messages: ImportIssueTriage.messages(of: queueItem),
                trackedDownloadState: queueItem.trackedDownloadState
            )
        case .torrent, .sab:
            .deadDownload
        case .arrHistory:
            .other
        }
    }

    /// Issues grouped by cause, the cause clearing most first.
    static func groups(_ items: [DownloadListItem]) -> [ImportIssueGroup] {
        Dictionary(grouping: items, by: cause(of:))
            .map { ImportIssueGroup(cause: $0.key, items: $0.value) }
            .sorted {
                $0.cause.priority != $1.cause.priority
                    ? $0.cause.priority < $1.cause.priority
                    : $0.items.count > $1.items.count
            }
    }
}

/// A fix the user asked for, waiting out its undo window.
struct ScheduledImportIssueFix: Equatable {
    let cause: ImportIssueCause
    let count: Int
}

/// The card heading each cause in Issues: what happened, how many downloads, and
/// the fix as one button. While a destructive fix waits, the button becomes Undo.
struct ImportIssueGroupHeader: View {
    let group: ImportIssueGroup
    let scheduled: ScheduledImportIssueFix?
    let isWorking: Bool
    let onFix: () -> Void
    let onUndo: () -> Void
    let onOpenPathMappings: () -> Void

    private var tint: Color {
        switch group.cause {
        case .path: .red
        case .alreadyHave: .green
        case .badRelease: .orange
        case .deadDownload: .pink
        case .cantMatch: .purple
        case .other: .secondary
        }
    }

    private var fixTitle: String? {
        let count = group.fixableQueueItems.count
        guard count > 0 else { return nil }
        switch group.cause.fix {
        case .checkAgain: return "Check Again"
        case .remove: return count == 1 ? "Remove" : "Remove All \(count)"
        case .blocklistAndSearch: return count == 1 ? "Blocklist & Search" : "Blocklist & Search All \(count)"
        case .none: return nil
        }
    }

    /// What the fix button says about itself: removing and blocklisting are
    /// destructive, checking again is not. "Remove" used to be green, which read
    /// as the safe choice.
    private var fixTint: Color {
        switch group.cause.fix {
        case .remove: .red
        case .blocklistAndSearch: .orange
        case .checkAgain, .none: .accentColor
        }
    }

    var body: some View {
        // The glyph keeps a 20pt column, 12pt from the text, like the rows'
        // service glyphs.
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: group.cause.systemImage)
                .font(.headline)
                .foregroundStyle(tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(group.cause.title)
                        .font(.headline)
                    // A capsule beside the title, not a bare number at the far
                    // edge, where it read as a stray digit.
                    Text("\(group.items.count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(tint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(tint.opacity(0.15), in: .capsule)
                        .accessibilityLabel("\(group.items.count) \(group.items.count == 1 ? "download" : "downloads")")
                }
                Text(scheduledText ?? group.cause.explanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)

                HStack(spacing: 8) {
                    if scheduled != nil {
                        Button("Undo", action: onUndo)
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("issue-fix-undo-\(group.cause.rawValue)")
                    } else if isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        if let fixTitle {
                            Button(fixTitle, action: onFix)
                                .buttonStyle(.borderedProminent)
                                .tint(fixTint)
                                .accessibilityIdentifier("issue-fix-\(group.cause.rawValue)")
                        }
                        if group.cause == .path {
                            Button("Path Mappings", action: onOpenPathMappings)
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("issue-path-mappings")
                        }
                    }
                }
                .controlSize(.small)
                .buttonBorderShape(.capsule)
                .padding(.top, 2)
            }
        }
        // A tinted card, so the cause reads as the heading of the downloads under
        // it. Drawn bare, in the rows' own columns, it looked like one more row
        // and nobody could tell it was a heading.
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.1), in: .rect(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(tint.opacity(0.25), lineWidth: 1)
        }
        // Room above each cause so the groups read as groups; the plain list has
        // no section spacing of its own.
        .padding(.top, 12)
        .padding(.bottom, 4)
        .animation(.snappy, value: scheduled)
        .animation(.snappy, value: isWorking)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("issue-group-\(group.cause.rawValue)")
    }

    private var scheduledText: String? {
        guard let scheduled else { return nil }
        let noun = scheduled.count == 1 ? "download" : "downloads"
        switch group.cause.fix {
        case .remove: return "Removing \(scheduled.count) \(noun)…"
        case .blocklistAndSearch: return "Blocklisting \(scheduled.count) \(noun) and searching again…"
        default: return nil
        }
    }
}

// MARK: - One issue's fix

/// The button an import issue leads with on its card: the one thing that clears
/// that cause. The card used to offer four unlabelled icons and a hint about
/// root folders, whatever the cause, so the fix was there but not findable.
nonisolated enum ImportIssueCardFix: Equatable, Sendable {
    case manualImport
    case checkAgain
    case remove
    case blocklistAndSearch

    var title: String {
        switch self {
        case .manualImport: "Manual Import"
        case .checkAgain: "Check Again"
        case .remove: "Remove Download"
        case .blocklistAndSearch: "Blocklist and Search"
        }
    }

    var systemImage: String {
        switch self {
        case .manualImport: "tray.and.arrow.down.fill"
        case .checkAgain: "arrow.clockwise"
        case .remove: "trash"
        case .blocklistAndSearch: "hand.raised.fill"
        }
    }

    /// `nil` when the cause's fix isn't available for this row - Manual Import
    /// needs the path the Arr would import from, and a blocklist needs a release
    /// the Arr can blocklist. The card then leads with its menu alone.
    static func primary(for cause: ImportIssueCause, hasImportPath: Bool, canBlocklist: Bool) -> ImportIssueCardFix? {
        switch cause {
        case .path: .checkAgain
        case .alreadyHave: .remove
        case .badRelease, .deadDownload: canBlocklist ? .blocklistAndSearch : .remove
        case .cantMatch, .other: hasImportPath ? .manualImport : nil
        }
    }
}

extension ArrServiceManager {
    /// Asks one server to look at its finished downloads again
    /// (`RefreshMonitoredDownloads`), which retries their imports. Waits for the
    /// command to finish so a queue re-read afterwards sees the outcome.
    func checkImportsAgain(service: ArrServiceType, instanceID: UUID) async throws {
        let command: ArrCommand
        switch service {
        case .sonarr:
            guard let client = sonarrClient(for: instanceID) ?? sonarrClient else { return }
            command = try await client.postCommandAndWait(name: "RefreshMonitoredDownloads", timeout: .seconds(60))
        case .radarr:
            guard let client = radarrClient(for: instanceID) ?? radarrClient else { return }
            command = try await client.postCommandAndWait(name: "RefreshMonitoredDownloads", timeout: .seconds(60))
        default:
            return
        }
        if command.status?.lowercased() == "failed" {
            throw ImportCheckFailed(errorDescription: command.exception ?? command.message ?? "The server couldn’t finish checking its downloads.")
        }
    }

    /// Searches for another release of what a removed queue row was for: the
    /// episode, else the series, else the film.
    func searchAgain(for item: ArrQueueItem, service: ArrServiceType, instanceID: UUID) async throws {
        switch service {
        case .sonarr:
            guard let client = sonarrClient(for: instanceID) ?? sonarrClient else { return }
            if let episodeId = item.episodeId {
                _ = try await client.searchEpisodes(episodeIds: [episodeId])
            } else if let seriesId = item.seriesId {
                _ = try await client.searchSeries(seriesId: seriesId)
            }
        case .radarr:
            guard let client = radarrClient(for: instanceID) ?? radarrClient, let movieId = item.movieId else { return }
            _ = try await client.searchMovie(movieIds: [movieId])
        default:
            return
        }
    }
}

private struct ImportCheckFailed: LocalizedError {
    let errorDescription: String?
}

// MARK: - A download's import, seen from the download

/// What Sonarr or Radarr is doing with one client download, matched on the
/// download ID it recorded at grab time.
///
/// The download client and the Arr each tell half the story: SABnzbd says a job
/// is Completed, Radarr says it can't import it. Shown apart, the Completed row
/// and the job's detail read as done while the same download sits in Issues.
/// This is the join, so the client's row and screen can say the import is stuck.
struct DownloadImportStatus {
    let record: ArrInstanced<ArrQueueItem>
    /// Set when the import is stuck; `nil` while it is grabbed and going normally.
    let problem: ImportIssueCause?
    let messages: [String]

    var serviceName: String { record.instance.serviceType.displayName }
    var isMovie: Bool { record.value.movieId != nil }

    /// The film or series, opened on its import issues when there are any.
    var destination: ArrMediaDestination? {
        if problem != nil {
            return record.value.arrMediaDestination(instanceID: record.instance.id)
        }
        if let movieId = record.value.movieId {
            return .movie(id: movieId, instanceID: record.instance.id)
        }
        if let seriesId = record.value.seriesId {
            return .series(id: seriesId, instanceID: record.instance.id)
        }
        return nil
    }

    static func find(downloadID: String, in queue: [ArrInstanced<ArrQueueItem>]) -> DownloadImportStatus? {
        let matches = queue.filter {
            $0.value.downloadId?.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(downloadID) == .orderedSame
        }
        // A season pack is one download and many queue rows; a stuck one wins.
        guard let record = matches.first(where: { $0.value.isImportIssueQueueItem })
            ?? matches.first(where: { $0.value.seriesId != nil || $0.value.movieId != nil })
            ?? matches.first else { return nil }
        guard record.value.isImportIssueQueueItem else {
            // Nothing wrong and nothing to open: no section at all.
            guard record.value.seriesId != nil || record.value.movieId != nil else { return nil }
            return DownloadImportStatus(record: record, problem: nil, messages: [])
        }
        let messages = ImportIssueTriage.messages(of: record.value)
        return DownloadImportStatus(
            record: record,
            problem: ImportIssueTriage.cause(messages: messages, trackedDownloadState: record.value.trackedDownloadState),
            messages: messages
        )
    }
}

extension ArrServiceManager {
    /// See `DownloadImportStatus`.
    func importStatus(forDownloadID downloadID: String) -> DownloadImportStatus? {
        DownloadImportStatus.find(downloadID: downloadID, in: queueItemsBySource)
    }

    /// The library title a queue record is for, once the library has loaded.
    func libraryTitle(for record: ArrInstanced<ArrQueueItem>) -> String? {
        if let movieId = record.value.movieId {
            return movieLibrary.items(for: record.instance.id).first { $0.id == movieId }?.title
        }
        if let seriesId = record.value.seriesId {
            return seriesLibrary.items(for: record.instance.id).first { $0.id == seriesId }?.title
        }
        return nil
    }
}

/// The Library section of a download's detail: which film or series it is for,
/// and - when the import is stuck - what went wrong in plain words, with the way
/// to fix it. Shared by `TorrentDetailView` and `SABnzbdJobDetailView` so the two
/// cannot disagree about the same download.
struct DownloadLibrarySection: View {
    /// Optional: the download screens also open where no Arr stack is injected.
    @Environment(ArrServiceManager.self) private var serviceManager: ArrServiceManager?
    @State private var manualImport: ArrQueueImportIssueResolution?

    let status: DownloadImportStatus
    let title: String?

    private var mediaTitle: String { title ?? (status.isMovie ? "Movie" : "Series") }

    private var importPath: String? {
        status.record.value.outputPath.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The same lead fix the film's issue card offers. Only Manual Import is run
    /// from here: the others change the queue and belong beside it, on the card.
    private var fix: ImportIssueCardFix? {
        status.problem.flatMap {
            ImportIssueCardFix.primary(for: $0, hasImportPath: importPath != nil, canBlocklist: status.record.value.canBeBlocklisted)
        }
    }

    var body: some View {
        Section {
            if let problem = status.problem {
                VStack(alignment: .leading, spacing: 6) {
                    Label(problem.title, systemImage: problem.systemImage)
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text("Downloaded, but not in your library yet. \(problem.detailExplanation(service: status.serviceName))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let said = status.messages.first {
                        Text("\(status.serviceName): \(said)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
            }
            if fix == .manualImport, let importPath, serviceManager != nil {
                Button {
                    manualImport = ArrQueueImportIssueResolution(
                        id: status.record.value.id,
                        path: importPath,
                        service: status.record.instance.serviceType,
                        libraryItemID: status.record.value.movieId ?? status.record.value.seriesId,
                        title: status.record.value.title ?? mediaTitle,
                        status: "Import Pending",
                        message: status.messages.first ?? status.problem?.title ?? "",
                        rootFolder: nil
                    )
                } label: {
                    Label(ImportIssueCardFix.manualImport.title, systemImage: ImportIssueCardFix.manualImport.systemImage)
                        .fontWeight(.semibold)
                }
                .accessibilityIdentifier("download-manual-import")
            }
            if let destination = status.destination {
                NavigationLink {
                    ArrMediaDetailPane(destination: destination)
                } label: {
                    Label(
                        status.problem == nil || fix == .manualImport ? "Open \(mediaTitle)" : "Fix in \(mediaTitle)",
                        systemImage: status.isMovie ? "film" : "tv"
                    )
                }
                .accessibilityIdentifier("download-open-in-library")
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.stack")
                Text("Library")
            }
        }
        .sheet(item: $manualImport) { resolution in
            if let serviceManager {
                ArrQueueImportIssueResolutionSheet(
                    resolution: resolution,
                    serviceManager: serviceManager,
                    onImportCompleted: { await serviceManager.refreshQueues() }
                )
            }
        }
    }
}

#if DEBUG
#Preview("Library section – import stuck") {
    let json = """
    { "id": 1, "title": "Example", "size": 1000, "sizeleft": 0, "status": "completed", "downloadId": "nzo", "movieId": 7, "trackedDownloadStatus": "warning", "trackedDownloadState": "importPending", "statusMessages": [{ "title": "Example", "messages": ["Found matching movie via grab history, but release was matched to movie by ID. Manual Import required."] }] }
    """
    let item = try! JSONDecoder().decode(ArrQueueItem.self, from: Data(json.utf8))
    let instance = ArrInstanceRef(id: UUID(), serviceType: .radarr, displayName: "Radarr", tier: .hd)
    let status = DownloadImportStatus.find(downloadID: "nzo", in: [ArrInstanced(item, on: instance, elementID: "1")])!
    return NavigationStack {
        Form {
            DownloadLibrarySection(status: status, title: "The Naked Gun 33⅓: The Final Insult")
        }
    }
}
#endif
