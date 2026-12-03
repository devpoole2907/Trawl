import Foundation
import Observation

@MainActor
@Observable
final class DownloadsViewModel {
    var searchText = ""

    /// Arr queue rows the user has just removed. The queue cache lives on
    /// `ArrServiceManager` now and is refreshed by a poller this view model doesn't
    /// own, so a poll already in flight when the delete landed would otherwise put
    /// the row straight back. Keys stay suppressed until the shared cache agrees
    /// the row is gone.
    private var removedQueueItemKeys: Set<String> = []

    /// Whether this view model is currently holding a fast-cadence request open.
    /// Keeps `begin`/`end` balanced across appear/disappear.
    private var isFastPollingActive = false

    // MARK: - Polling

    /// The Arr queue is polled centrally by `ArrServiceManager` - Downloads only
    /// asks it to speed up while the tab is on screen.
    func startPolling(serviceManager: ArrServiceManager) {
        serviceManager.startQueuePolling()
        guard !isFastPollingActive else { return }
        isFastPollingActive = true
        serviceManager.beginFastQueuePolling()
    }

    func stopPolling(serviceManager: ArrServiceManager) {
        guard isFastPollingActive else { return }
        isFastPollingActive = false
        serviceManager.endFastQueuePolling()
    }

    func refresh(serviceManager: ArrServiceManager, retryDisconnected: Bool = false) async {
        if retryDisconnected {
            await serviceManager.retryDisconnected()
        }
        await serviceManager.refreshQueues()
        pruneRemovedQueueItems(serviceManager: serviceManager)
    }

    /// Which client's downloads the list is showing.
    ///
    /// The tab used to swap in a whole SABnzbd screen and a whole qBittorrent screen
    /// for these, each with its own list, chrome and lifecycle. They are not
    /// different screens: they are the same rows this already builds, narrowed to one
    /// client - and narrowing here is what lets the tab stay one view.
    ///
    /// `.all` folds a download into its *arr queue row when one claims it, because
    /// the blended list is about titles. A single-client scope does not fold: asking
    /// for qBittorrent's downloads and being shown fewer than qBittorrent has, because
    /// Sonarr happens to be importing one, would be a lie about that client.
    enum DownloadScope: Hashable {
        case all
        case torrents
        case sab
    }

    private func searchFiltered(_ items: [DownloadListItem]) -> [DownloadListItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return items }
        return items.filter { $0.searchableText.localizedStandardContains(query) }
    }

    /// Every torrent the client holds, filtered by the same sections the blended
    /// list uses, so switching scope changes *which* downloads are listed and never
    /// what the segments mean.
    static func torrentItems(for section: DownloadSection, torrents: [Torrent]) -> [DownloadListItem] {
        let sorted = torrents.sorted { $0.addedOn > $1.addedOn }
        switch section {
        case .active:
            return sorted.filter { isActive($0) }.map(DownloadListItem.torrent)
        case .queue:
            return sorted.filter { isWaiting($0) }.map(DownloadListItem.torrent)
        case .completed:
            return sorted
                .filter { $0.state.isCompleted && $0.state.filterCategory == .paused }
                .map(DownloadListItem.torrent)
        case .seeding:
            return sorted
                .filter { $0.state.filterCategory == .seeding }
                .map(DownloadListItem.torrent)
        case .history:
            // qBittorrent keeps no history of its own - a removed torrent is gone.
            return []
        case .issues:
            return sorted
                .filter { $0.state.filterCategory == .errored }
                .map(DownloadListItem.torrent)
        }
    }

    static func sabItems(
        for section: DownloadSection,
        activeJobs: [SABnzbdJob],
        historyJobs: [SABnzbdJob]
    ) -> [DownloadListItem] {
        switch section {
        case .active:
            return activeJobs.filter { isActive($0) }.map(DownloadListItem.sab)
        case .queue:
            return activeJobs.filter { isWaiting($0) }.map(DownloadListItem.sab)
        case .completed:
            return historyJobs
                .filter { $0.normalizedStatus == .completed }
                .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
                .map(DownloadListItem.sab)
        case .seeding:
            // Usenet does not seed.
            return []
        case .history:
            return historyJobs
                .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
                .map(DownloadListItem.sab)
        case .issues:
            return (activeJobs + historyJobs)
                .filter { $0.normalizedStatus == .failed }
                .map(DownloadListItem.sab)
        }
    }

    /// What `items` was last asked for, and what it answered.
    ///
    /// `DownloadsView` reads `items` a dozen times in one body pass - for the empty
    /// checks, the row list, the animation key, the selection count, the toolbar
    /// signature - and the body runs every frame while scrolling. Without this,
    /// the whole merge/match/filter/sort ran a dozen times per frame.
    ///
    /// The key is built from revisions rather than from the collections themselves
    /// so that checking it is O(1). Each revision moves when its source changes, so
    /// a hit means the inputs are the ones the cached answer was computed from.
    private struct ItemsCacheKey: Equatable {
        let section: DownloadSection
        let scope: DownloadScope
        let searchText: String
        let queueRevision: Int
        let sabRevision: Int
        let torrentsRevision: Int
        let suppressedKeys: Int
        let sortOrder: DownloadSortCriterion?
    }

    @ObservationIgnored private var cachedItemsKey: ItemsCacheKey?
    @ObservationIgnored private var cachedItems: [DownloadListItem] = []

    func items(
        for section: DownloadSection,
        scope: DownloadScope = .all,
        serviceManager: ArrServiceManager,
        torrents: [String: Torrent],
        sabActiveJobs: [SABnzbdJob],
        sabHistoryJobs: [SABnzbdJob],
        sabRevision: Int,
        torrentsRevision: Int,
        sortedBy sortOrder: DownloadSortCriterion? = nil
    ) -> [DownloadListItem] {
        // Read on every call, hit or miss, so the caller stays subscribed to the
        // things that invalidate this. A cache that skipped these reads would stop
        // the list updating at all.
        let key = ItemsCacheKey(
            section: section,
            scope: scope,
            searchText: searchText,
            queueRevision: serviceManager.queueRevision,
            sabRevision: sabRevision,
            torrentsRevision: torrentsRevision,
            suppressedKeys: removedQueueItemKeys.count,
            sortOrder: sortOrder
        )
        if cachedItemsKey == key { return cachedItems }
        // Sorted inside the cache. Sorting the cached rows on the way out ran the
        // whole sort - and, for History, an event-name formatter per row - on every
        // one of the ~20 reads of `DownloadsView.items` per update; Instruments on
        // device showed 350 ms stalls while sitting on History.
        let unsorted = computeItems(
            for: section,
            scope: scope,
            serviceManager: serviceManager,
            torrents: torrents,
            sabActiveJobs: sabActiveJobs,
            sabHistoryJobs: sabHistoryJobs
        )
        let result = sortOrder.map { unsorted.sortedByDownloadOrder($0) } ?? unsorted
        cachedItemsKey = key
        cachedItems = result
        return result
    }

    /// The segments to show: those with something in them, plus the one the user
    /// is on - leaving it would yank the screen away mid-use.
    static func visibleSections(
        _ available: [DownloadSection],
        nonEmpty: Set<DownloadSection>,
        selected: DownloadSection
    ) -> [DownloadSection] {
        available.filter { $0 == selected || nonEmpty.contains($0) }
    }

    /// Where to land when Downloads opens on an empty segment: the first one with
    /// something in it, or nil to stay - when the current one has downloads, or
    /// when every segment is empty.
    static func landingSection(
        _ available: [DownloadSection],
        nonEmpty: Set<DownloadSection>,
        selected: DownloadSection
    ) -> DownloadSection? {
        guard !nonEmpty.isEmpty, !nonEmpty.contains(selected) else { return nil }
        return available.first(where: nonEmpty.contains)
    }

    @ObservationIgnored private var cachedNonEmptyKey: ItemsCacheKey?
    @ObservationIgnored private var cachedNonEmpty: Set<DownloadSection> = []

    /// Which of `candidates` hold at least one download in `scope`, ignoring the
    /// search field - a search narrows the list, it doesn't remove segments.
    ///
    /// Drives hiding empty segments. Cached on the same revisions as `items`, so the
    /// per-section pass runs when the data changes, not on every body pass.
    func nonEmptySections(
        _ candidates: [DownloadSection],
        scope: DownloadScope,
        serviceManager: ArrServiceManager,
        torrents: [String: Torrent],
        sabActiveJobs: [SABnzbdJob],
        sabHistoryJobs: [SABnzbdJob],
        sabRevision: Int,
        torrentsRevision: Int
    ) -> Set<DownloadSection> {
        let key = ItemsCacheKey(
            section: candidates.first ?? .active,
            scope: scope,
            searchText: candidates.map(\.rawValue).joined(separator: ","),
            queueRevision: serviceManager.queueRevision,
            sabRevision: sabRevision,
            torrentsRevision: torrentsRevision,
            suppressedKeys: removedQueueItemKeys.count,
            sortOrder: nil
        )
        if cachedNonEmptyKey == key { return cachedNonEmpty }
        let result = Set(candidates.filter { section in
            !computeItems(
                for: section,
                scope: scope,
                serviceManager: serviceManager,
                torrents: torrents,
                sabActiveJobs: sabActiveJobs,
                sabHistoryJobs: sabHistoryJobs,
                applyingSearch: false
            ).isEmpty
        })
        cachedNonEmptyKey = key
        cachedNonEmpty = result
        return result
    }

    private func computeItems(
        for section: DownloadSection,
        scope: DownloadScope,
        serviceManager: ArrServiceManager,
        torrents: [String: Torrent],
        sabActiveJobs: [SABnzbdJob],
        sabHistoryJobs: [SABnzbdJob],
        applyingSearch: Bool = true
    ) -> [DownloadListItem] {
        let finish: ([DownloadListItem]) -> [DownloadListItem] = { applyingSearch ? self.searchFiltered($0) : $0 }
        switch scope {
        case .all:
            break
        case .torrents:
            return finish(
                Self.torrentItems(for: section, torrents: Array(torrents.values))
            )
        case .sab:
            return finish(
                Self.sabItems(
                    for: section,
                    activeJobs: sabActiveJobs,
                    historyJobs: sabHistoryJobs
                )
            )
        }

        let matched = Self.match(
            queueRecords: arrQueueRecords(serviceManager: serviceManager),
            torrents: torrents,
            sabActiveJobs: sabActiveJobs,
            sabHistoryJobs: sabHistoryJobs
        )
        let queueItems = matched.queueItems
        let unmatchedTorrents = matched.unmatchedTorrents
        let unmatchedSABJobs = matched.unmatchedSABJobs
        let unmatchedSABHistoryJobs = matched.unmatchedSABHistoryJobs
        let result: [DownloadListItem]

        switch section {
        case .active:
            let activeQueue = queueItems.filter { item in
                guard case .arrQueue(let record, _, let torrent, let job, _) = item else { return false }
                return Self.activity(of: record, linkedTorrent: torrent, linkedSABJob: job) == .active
                    && !Self.needsAttention(record, linkedTorrent: torrent, linkedSABJob: job)
            }
            let activeTorrents = unmatchedTorrents
                .filter { Self.isActive($0) }
                .sorted { $0.addedOn > $1.addedOn }
                .map(DownloadListItem.torrent)
            let activeSAB = unmatchedSABJobs
                .filter { Self.isActive($0) }
                .map(DownloadListItem.sab)
            result = Self.oneRowPerDownload(activeQueue) + activeTorrents + activeSAB

        case .queue:
            let waitingQueue = queueItems.filter { item in
                guard case .arrQueue(let record, _, let torrent, let job, _) = item else { return false }
                return Self.activity(of: record, linkedTorrent: torrent, linkedSABJob: job) == .waiting
                    && !Self.needsAttention(record, linkedTorrent: torrent, linkedSABJob: job)
            }
            let waitingTorrents = unmatchedTorrents
                .filter { Self.isWaiting($0) }
                .sorted { $0.addedOn > $1.addedOn }
                .map(DownloadListItem.torrent)
            let waitingSAB = unmatchedSABJobs
                .filter { Self.isWaiting($0) }
                .map(DownloadListItem.sab)
            result = Self.oneRowPerDownload(waitingQueue) + waitingTorrents + waitingSAB

        case .completed:
            // Finished but not uploading - paused or stopped on the seeding side.
            // `isCompleted` alone means "fully downloaded", which is why these used
            // to sit in Seeding alongside torrents that were actually seeding.
            let completedTorrents = unmatchedTorrents
                .filter { $0.state.isCompleted && $0.state.filterCategory == .paused }
                .sorted { $0.addedOn > $1.addedOn }
                .map(DownloadListItem.torrent)
            // Completed represents the download client's terminal state. Do not
            // apply live Arr-queue reconciliation here: Sonarr/Radarr can retain
            // the same download ID while importing, which otherwise consumes the
            // completed SAB row and leaves this section unexpectedly empty.
            let completedSAB = sabHistoryJobs
                .filter { $0.normalizedStatus == .completed }
                .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
                .map(DownloadListItem.sab)
            result = completedTorrents + completedSAB

        case .seeding:
            // Actually uploading. Unmatched only: a completed-but-still-importing
            // torrent is already rendered as its Arr queue row over in Active.
            result = unmatchedTorrents
                .filter { $0.state.filterCategory == .seeding }
                .sorted { $0.addedOn > $1.addedOn }
                .map(DownloadListItem.torrent)

        case .history:
            let arrHistory = arrHistoryItems(serviceManager: serviceManager)
            // Same downloadId reconciliation the queue does: Arr history already
            // names the grab, so drop the SABnzbd row for the same nzo.
            let arrDownloadIDs = Set(
                arrHistory.compactMap { historyItem -> String? in
                    let downloadID = historyItem.record.downloadId?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    guard let downloadID, !downloadID.isEmpty else { return nil }
                    return downloadID
                }
            )
            let sabHistory = unmatchedSABHistoryJobs
                .filter { !arrDownloadIDs.contains($0.id.lowercased()) }
                .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
                .map(DownloadListItem.sab)
            result = arrHistory.map(DownloadListItem.arrHistory) + sabHistory

        case .issues:
            result = Self.issueItems(matched)
        }

        return finish(result)
    }

    // MARK: - App-wide failures

    /// Everything in the app that needs a human right now - Arr import issues,
    /// errored torrents, failed SABnzbd jobs - composed exactly the way the Downloads
    /// Issues segment composes them, because it runs the same code. The notifications
    /// sheet reads this too, so both issue lists stay in agreement.
    ///
    /// Every input is optional: an unconfigured qBittorrent passes an empty
    /// `torrents`, an unconfigured SABnzbd passes empty job lists, and an
    /// unconfigured Sonarr/Radarr leaves the shared queue cache empty.
    static func attentionItems(
        serviceManager: ArrServiceManager,
        torrents: [String: Torrent],
        sabActiveJobs: [SABnzbdJob],
        sabHistoryJobs: [SABnzbdJob]
    ) -> [DownloadListItem] {
        issueItems(
            match(
                queueRecords: serviceManager.queueItemsBySource,
                torrents: torrents,
                sabActiveJobs: sabActiveJobs,
                sabHistoryJobs: sabHistoryJobs
            )
        )
    }

    // MARK: - Queue actions

    /// Whether "Blocklist & Search Again" can be offered - Sonarr needs an episode
    /// (or at least a series) and Radarr needs a movie to search for.
    nonisolated static func canSearchAgain(_ item: ArrQueueItem, source: ArrServiceType) -> Bool {
        switch source {
        case .sonarr: item.episodeId != nil || item.seriesId != nil
        case .radarr: item.movieId != nil
        default: false
        }
    }

    /// What a swipe or context-menu removal asks before it acts.
    ///
    /// Removing a queue item also deletes the download from its client, files and
    /// all, so a mis-swipe on a nearly finished download loses it. The client's own
    /// deletes (a torrent, a SABnzbd job) already asked first; these now do too.
    /// The tap dialog's buttons don't, because that dialog is itself the question.
    nonisolated struct QueueRemovalConfirmation: Equatable, Sendable {
        let title: String
        let confirmLabel: String
        let message: String
    }

    nonisolated static func removalConfirmation(
        for item: ArrQueueItem,
        source: ArrServiceType,
        blocklist: Bool,
        searchAgain: Bool
    ) -> QueueRemovalConfirmation {
        let name = item.title.map { "“\($0)”" } ?? "this download"
        let percent = Int((item.progress * 100).rounded(.down))
        let progress = percent > 0 && percent < 100 ? " It's \(percent)% done." : ""
        var message = "\(source.displayName) removes it from the download client and deletes what's downloaded so far.\(progress)"
        if searchAgain {
            message += " This release won't be grabbed again, and \(source.displayName) looks for another."
        } else if blocklist {
            message += " This release won't be grabbed again."
        }
        message += " This can't be undone."
        let confirmLabel = searchAgain ? "Blocklist & Search Again" : (blocklist ? "Blocklist & Remove" : "Remove")
        return QueueRemovalConfirmation(title: "Remove \(name)?", confirmLabel: confirmLabel, message: message)
    }

    /// Removes an Arr queue item (and the download from its client), optionally
    /// blocklisting the release and kicking off a fresh search for it.
    /// Returns an error description on failure, `nil` on success.
    func removeQueueItem(
        _ item: ArrQueueItem,
        source: ArrServiceType,
        instance: ArrInstanceRef?,
        blocklist: Bool,
        searchAgain: Bool,
        serviceManager: ArrServiceManager
    ) async -> String? {
        do {
            switch source {
            case .sonarr:
                // Routed to the server that is actually running this download.
                // Both instances number their queue rows from the same sequence,
                // so sending the delete to the wrong one either 404s or removes
                // an unrelated download that happens to share the ID.
                guard let client = instance.flatMap({ serviceManager.sonarrClient(for: $0.id) })
                        ?? serviceManager.sonarrClient else { return "Sonarr isn’t connected." }
                try await client.deleteQueueItem(id: item.id, removeFromClient: true, blocklist: blocklist)
                if searchAgain {
                    if let episodeId = item.episodeId {
                        _ = try await client.searchEpisodes(episodeIds: [episodeId])
                    } else if let seriesId = item.seriesId {
                        _ = try await client.searchSeries(seriesId: seriesId)
                    }
                }
            case .radarr:
                guard let client = instance.flatMap({ serviceManager.radarrClient(for: $0.id) })
                        ?? serviceManager.radarrClient else { return "Radarr isn’t connected." }
                try await client.deleteQueueItem(id: item.id, removeFromClient: true, blocklist: blocklist)
                if searchAgain, let movieId = item.movieId {
                    _ = try await client.searchMovie(movieIds: [movieId])
                }
            default:
                return "This queue item can’t be modified from Downloads."
            }
        } catch {
            return error.localizedDescription
        }

        // Drop the row immediately so the list reflects the action even if a poll
        // is mid-flight and swallows the refresh below. Suppression (rather than a
        // direct edit of the shared cache) is what survives that poll landing.
        // Must match ArrInstanced's own id, which is what `arrQueueRecords`
        // filters against - a key built any other way would suppress nothing.
        if let instance {
            removedQueueItemKeys.insert("\(instance.id.uuidString):\(item.id)")
        }
        if blocklist {
            await serviceManager.loadBlocklist()
        }
        await refresh(serviceManager: serviceManager)
        return nil
    }

    // MARK: - Fixing issues by cause

    /// A group fix the user asked for, waiting out `issueFixUndoWindow`. Held here,
    /// not in the view, so it survives the Downloads screen being rebuilt.
    private(set) var scheduledIssueFix: ScheduledImportIssueFix?
    /// Causes whose fix is being sent right now.
    private(set) var workingIssueCauses: Set<ImportIssueCause> = []
    @ObservationIgnored private var issueFixTask: Task<Void, Never>?
    @ObservationIgnored var issueFixUndoWindow: Duration = .seconds(4)

    /// Applies a cause's fix to every *arr queue row in the group. A destructive fix
    /// waits for Undo first; "Check Again" goes straight out.
    ///
    /// `onFinish` gets what actually happened - see `ImportIssueFixResult`.
    @discardableResult
    func applyFix(
        to group: ImportIssueGroup,
        serviceManager: ArrServiceManager,
        onFinish: @escaping @MainActor (ImportIssueFixResult) -> Void
    ) -> Task<Void, Never>? {
        let targets = group.fixableQueueItems
        guard !targets.isEmpty, scheduledIssueFix == nil, !workingIssueCauses.contains(group.cause) else { return nil }
        let cause = group.cause

        if cause.fix == .checkAgain {
            workingIssueCauses.insert(cause)
            return Task { [weak self] in
                guard let self else { return }
                var result = ImportIssueFixResult(attempted: targets.count)
                if let error = await self.checkImportsAgain(targets.map { ($0.source, $0.instance) }, serviceManager: serviceManager) {
                    result.firstError = error
                } else {
                    result.recordCheckAgain(targets, against: serviceManager.queueItemsBySource, cause: cause)
                }
                self.workingIssueCauses.remove(cause)
                onFinish(result)
            }
        }

        guard cause.fix.isDestructive else { return nil }
        scheduledIssueFix = ScheduledImportIssueFix(cause: cause, count: targets.count)
        let window = issueFixUndoWindow
        let task = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard let self, !Task.isCancelled, self.scheduledIssueFix?.cause == cause else { return }
            self.scheduledIssueFix = nil
            self.workingIssueCauses.insert(cause)
            var fixed = 0
            var firstError: String?
            for target in targets {
                let search = cause.fix == .blocklistAndSearch
                    && DownloadsViewModel.canSearchAgain(target.item, source: target.source)
                let error = await self.removeQueueItem(
                    target.item,
                    source: target.source,
                    instance: target.instance,
                    blocklist: cause.fix == .blocklistAndSearch,
                    searchAgain: search,
                    serviceManager: serviceManager
                )
                if let error { firstError = firstError ?? error } else { fixed += 1 }
            }
            self.workingIssueCauses.remove(cause)
            onFinish(ImportIssueFixResult(attempted: targets.count, fixed: fixed, firstError: firstError))
        }
        issueFixTask = task
        return task
    }

    func undoIssueFix() {
        issueFixTask?.cancel()
        issueFixTask = nil
        scheduledIssueFix = nil
    }

    /// Asks each server holding these rows to look at its finished downloads again
    /// (`RefreshMonitoredDownloads`), which retries their imports - what fixing a
    /// path mapping or permission needs to take effect.
    ///
    /// Waits for each server to finish before re-reading the queue. Reading it the
    /// moment the command was accepted saw every row unchanged, and the banner said
    /// "Issues Fixed" about downloads that were still stuck.
    private func checkImportsAgain(
        _ targets: [(source: ArrServiceType, instance: ArrInstanceRef?)],
        serviceManager: ArrServiceManager
    ) async -> String? {
        var seen = Set<String>()
        do {
            for target in targets {
                let key = target.instance?.id.uuidString ?? target.source.rawValue
                guard seen.insert(key).inserted else { continue }
                switch target.source {
                case .sonarr:
                    guard let client = target.instance.flatMap({ serviceManager.sonarrClient(for: $0.id) })
                            ?? serviceManager.sonarrClient else { continue }
                    try Self.requireSuccess(await client.postCommandAndWait(name: "RefreshMonitoredDownloads", timeout: .seconds(60)))
                case .radarr:
                    guard let client = target.instance.flatMap({ serviceManager.radarrClient(for: $0.id) })
                            ?? serviceManager.radarrClient else { continue }
                    try Self.requireSuccess(await client.postCommandAndWait(name: "RefreshMonitoredDownloads", timeout: .seconds(60)))
                default:
                    continue
                }
            }
        } catch {
            return error.localizedDescription
        }
        await refresh(serviceManager: serviceManager)
        return nil
    }

    private struct CommandFailed: LocalizedError {
        let errorDescription: String?
    }

    private static func requireSuccess(_ command: ArrCommand) throws {
        guard command.status?.lowercased() == "failed" else { return }
        throw CommandFailed(errorDescription: command.exception ?? command.message ?? "The server couldn’t finish checking its downloads.")
    }

    // MARK: - Composition

    /// The Arr queue as Downloads sees it: the shared cache minus anything this view
    /// model has optimistically removed.
    private func arrQueueRecords(
        serviceManager: ArrServiceManager
    ) -> [ArrInstanced<ArrQueueItem>] {
        guard !removedQueueItemKeys.isEmpty else { return serviceManager.queueItemsBySource }
        return serviceManager.queueItemsBySource.filter {
            !removedQueueItemKeys.contains($0.id)
        }
    }

    /// Stops suppressing rows the shared cache has caught up on. A row the cache
    /// still reports stays hidden - the delete simply hasn't been picked up yet.
    private func pruneRemovedQueueItems(serviceManager: ArrServiceManager) {
        guard !removedQueueItemKeys.isEmpty else { return }
        let live = Set(serviceManager.queueItemsBySource.map(\.id))
        removedQueueItemKeys.formIntersection(live)
    }

    /// Arr queue rows linked to their download-client job, plus the torrents and
    /// SABnzbd jobs no Arr row claims. Shared with `attentionItems` so the app-wide
    /// failure list is built from exactly the same matching the tab uses.
    private static func match(
        queueRecords: [ArrInstanced<ArrQueueItem>],
        torrents: [String: Torrent],
        sabActiveJobs: [SABnzbdJob],
        sabHistoryJobs: [SABnzbdJob]
    ) -> MatchedDownloads {
        // History jobs are matched too: a failed grab leaves the SABnzbd queue and
        // lands in history while the Arr queue item stays behind as an import issue.
        // Active jobs come first so a live job always wins the link.
        let sabJobs = sabActiveJobs + sabHistoryJobs
        let queueItems = queueRecords
            .map { record in
                let source = record.instance.serviceType
                return DownloadListItem.arrQueue(
                    item: record.value,
                    source: source,
                    linkedTorrent: linkedTorrent(for: record.value, torrents: torrents),
                    linkedSABJob: linkedSABJob(for: record.value, jobs: sabJobs),
                    instance: record.instance
                )
            }
            .sorted { lhs, rhs in
                queueSortRank(lhs) < queueSortRank(rhs)
            }

        let linkedHashes = Set(queueItems.compactMap { item -> String? in
            guard case .arrQueue(_, _, let linkedTorrent, _, _) = item else { return nil }
            return linkedTorrent?.hash.lowercased()
        })
        let linkedSABIDs = Set(queueItems.compactMap { item -> String? in
            guard case .arrQueue(_, _, _, let linkedSABJob, _) = item else { return nil }
            return linkedSABJob?.id.lowercased()
        })

        return MatchedDownloads(
            queueItems: queueItems,
            unmatchedTorrents: torrents.values.filter { !linkedHashes.contains($0.hash.lowercased()) },
            unmatchedSABJobs: sabActiveJobs.filter { !linkedSABIDs.contains($0.id.lowercased()) },
            unmatchedSABHistoryJobs: sabHistoryJobs.filter { !linkedSABIDs.contains($0.id.lowercased()) }
        )
    }

    /// Sonarr reports a season pack once per episode, but the download client has
    /// one job. Keep one row in Active/Queue for that job on each Arr instance.
    /// Issues collapses on a looser key - see `oneRowPerIssue`.
    static func oneRowPerDownload(_ items: [DownloadListItem]) -> [DownloadListItem] {
        var seen: Set<String> = []
        return items.filter { item in
            guard case .arrQueue(let record, let source, _, _, let instance) = item,
                  let downloadID = record.downloadId?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased(),
                  !downloadID.isEmpty else { return true }
            let key = "\(instance?.id.uuidString ?? source.rawValue):\(downloadID)"
            return seen.insert(key).inserted
        }
    }

    /// The Issues equivalent of `oneRowPerDownload`, on a looser key.
    ///
    /// Issues used to keep the full queue, so one stuck season pack listed the same
    /// failure once per episode - eight identical rows, all opening the same screen,
    /// and an attention badge reading 8. Collapsing on the download ID alone would
    /// have fixed that at the cost of the reason Issues was left alone in the first
    /// place: two episodes in one pack can fail for genuinely different reasons, and
    /// silently dropping the second is worse than repeating the first.
    ///
    /// So the key is the download *plus* `importIssueSignature`. Identical repeats
    /// collapse to one row; a pack whose episodes failed differently still lists each
    /// distinct failure. A record with no download ID is always kept - it cannot be
    /// shown to be a repeat of anything.
    static func oneRowPerIssue(_ items: [DownloadListItem]) -> [DownloadListItem] {
        var seen: Set<String> = []
        return items.filter { item in
            guard case .arrQueue(let record, let source, _, _, let instance) = item,
                  let downloadID = record.downloadId?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased(),
                  !downloadID.isEmpty else { return true }
            let key = [
                instance?.id.uuidString ?? source.rawValue,
                downloadID,
                record.importIssueSignature
            ].joined(separator: ":")
            return seen.insert(key).inserted
        }
    }

    /// The single definition of "needs attention", rendered by the Issues segment
    /// and the notifications sheet.
    private static func issueItems(_ matched: MatchedDownloads) -> [DownloadListItem] {
        let queueIssues = Self.oneRowPerIssue(
            matched.queueItems.filter { item in
                guard case .arrQueue(let record, _, let torrent, let job, _) = item else { return false }
                return Self.needsAttention(record, linkedTorrent: torrent, linkedSABJob: job)
            }
        )
        let torrentIssues = matched.unmatchedTorrents
            .filter { $0.state.filterCategory == .errored }
            .sorted { $0.addedOn > $1.addedOn }
            .map(DownloadListItem.torrent)
        // Unmatched only, otherwise a failed job linked to an Arr queue item
        // shows up twice. The reduce collapses a job present in both the live
        // queue and history while keeping the order stable.
        let sabIssues = (matched.unmatchedSABJobs + matched.unmatchedSABHistoryJobs)
            .filter { $0.normalizedStatus == .failed }
            .reduce(into: [SABnzbdJob]()) { result, job in
                guard !result.contains(where: { $0.id == job.id }) else { return }
                result.append(job)
            }
            .map(DownloadListItem.sab)
        return queueIssues + torrentIssues + sabIssues
    }

    /// Cached on `queueRevision`, which moves if and only if the history actually
    /// changed.
    ///
    /// Building these is expensive in a way that is invisible from the call site:
    /// every `HistoryItem` parses its date out of a *string* with an
    /// `ISO8601DateFormatter`, which is ICU-backed. Rebuilding ~200 of them was
    /// costing 1.5s of main-thread time across an 18-second scroll, because the
    /// view recomputes `items` a dozen times per body pass and the body runs every
    /// frame.
    ///
    /// The revision is read on every call, cache hit or miss, so the view stays
    /// subscribed to it - a cache that skipped that read would stop the list ever
    /// updating again, which is a far worse bug than the one being fixed.
    private func arrHistoryItems(serviceManager: ArrServiceManager) -> [HistoryItem] {
        let revision = serviceManager.queueRevision
        if let cachedArrHistory, cachedArrHistoryRevision == revision {
            return cachedArrHistory
        }
        let sonarr = historyItems(serviceManager.sonarrHistory, serviceManager: serviceManager)
        let radarr = historyItems(serviceManager.radarrHistory, serviceManager: serviceManager)
        let merged = (sonarr + radarr).sorted { $0.sortDate > $1.sortDate }
        cachedArrHistory = merged
        cachedArrHistoryRevision = revision
        return merged
    }

    @ObservationIgnored private var cachedArrHistory: [HistoryItem]?
    @ObservationIgnored private var cachedArrHistoryRevision: Int = -1

    /// History is one merged, date-sorted list across both services and both of
    /// their instances, so a row has to say which server imported or grabbed the
    /// release - otherwise an HD grab and a 4K grab of the same title are two
    /// identical-looking lines.
    private func historyItems(
        _ records: [ArrInstanced<ArrHistoryRecord>],
        serviceManager: ArrServiceManager
    ) -> [HistoryItem] {
        // Hoisted out of the map. `showsInstanceProvenance` rebuilds a dictionary
        // from `storedProfiles` on every call, and the answer is a property of the
        // *service*, not of the record - so asking it once per record made ~400
        // dictionary allocations to compute two booleans.
        var showsInstance: [ArrServiceType: Bool] = [:]
        for serviceType in Set(records.map(\.instance.serviceType)) {
            showsInstance[serviceType] = serviceManager.showsInstanceProvenance(for: serviceType)
        }
        return records.map { record in
            HistoryItem(
                record: record.value,
                source: record.instance.serviceType,
                instance: record.instance,
                showsInstance: showsInstance[record.instance.serviceType] ?? false
            )
        }
    }

    private static func isActive(_ item: ArrQueueItem) -> Bool {
        let state = item.normalizedState
        return state == "downloading" || state == "importing" || state == "moving"
    }

    /// Which of the two in-progress sections a blended queue row belongs in.
    ///
    /// The download client wins whenever it has an opinion. `ArrQueueItem`'s state
    /// is the *import* lifecycle - downloading, importPending, imported - and stays
    /// "downloading" while the client has the job paused, so classifying from it
    /// alone put a paused SABnzbd download under Active in the blended list while
    /// the SABnzbd-scoped list, which reads the real client status, filed the same
    /// download under Queue. One download, two answers, depending only on which
    /// scope the user was looking at. The client is the one that knows whether
    /// bytes are moving.
    ///
    /// When the client's state is neither (seeding, completed, errored) the work
    /// left is the Arr's import, so its state decides. That also keeps this total:
    /// every non-issue queue row lands in exactly one section, as it did when this
    /// was a plain `isActive` / `!isActive` split.
    /// An *arr record belongs in Issues when the import is stuck, or when the
    /// download client reports a problem and the download isn't moving. A torrent
    /// that is stalled for a moment stays where it is rather than flickering into
    /// Issues; one the client has errored on (a folder it can't write, missing
    /// files) has nowhere else to show, because a torrent matched to a record is
    /// never listed on its own.
    static func needsAttention(_ item: ArrQueueItem, linkedTorrent: Torrent?, linkedSABJob: SABnzbdJob?) -> Bool {
        if item.isImportIssueQueueItem { return true }
        guard item.reportsDownloadClientProblem else { return false }
        if let linkedSABJob { return !isActive(linkedSABJob) && !isWaiting(linkedSABJob) }
        if let linkedTorrent { return !isActive(linkedTorrent) && !isWaiting(linkedTorrent) }
        return true
    }

    static func activity(
        of item: ArrQueueItem,
        linkedTorrent: Torrent?,
        linkedSABJob: SABnzbdJob?
    ) -> DownloadRowActivity {
        if let linkedSABJob {
            if isActive(linkedSABJob) { return .active }
            if isWaiting(linkedSABJob) { return .waiting }
        } else if let linkedTorrent {
            if isActive(linkedTorrent) { return .active }
            if isWaiting(linkedTorrent) { return .waiting }
        }
        return isActive(item) ? .active : .waiting
    }

    static func isActive(_ torrent: Torrent) -> Bool {
        switch torrent.state {
        case .downloading, .forcedDL, .metaDL, .stalledDL, .checkingDL, .allocating, .moving:
            true
        default:
            false
        }
    }

    static func isWaiting(_ torrent: Torrent) -> Bool {
        switch torrent.state {
        case .queuedDL, .pausedDL, .stoppedDL, .checkingResumeData:
            true
        default:
            false
        }
    }

    static func isActive(_ job: SABnzbdJob) -> Bool {
        switch job.normalizedStatus {
        case .downloading, .repairing, .unpacking, .processing:
            true
        default:
            false
        }
    }

    static func isWaiting(_ job: SABnzbdJob) -> Bool {
        switch job.normalizedStatus {
        case .waiting, .paused:
            true
        default:
            false
        }
    }

    private static func linkedTorrent(for item: ArrQueueItem, torrents: [String: Torrent]) -> Torrent? {
        guard let downloadID = item.downloadId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !downloadID.isEmpty else {
            return nil
        }
        return torrents[downloadID]
            ?? torrents[downloadID.lowercased()]
            ?? torrents[downloadID.uppercased()]
    }

    private static func linkedSABJob(for item: ArrQueueItem, jobs: [SABnzbdJob]) -> SABnzbdJob? {
        guard let downloadID = item.downloadId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !downloadID.isEmpty else {
            return nil
        }
        return jobs.first { $0.id.caseInsensitiveCompare(downloadID) == .orderedSame }
    }

    private static func queueSortRank(_ item: DownloadListItem) -> Double {
        guard case .arrQueue(let record, _, _, _, _) = item else { return .greatestFiniteMagnitude }
        return record.sizeleft ?? .greatestFiniteMagnitude
    }
}

/// Arr queue rows and the download-client jobs nothing claimed, resolved once per
/// composition pass and reused by every segment.
private struct MatchedDownloads {
    let queueItems: [DownloadListItem]
    let unmatchedTorrents: [Torrent]
    let unmatchedSABJobs: [SABnzbdJob]
    let unmatchedSABHistoryJobs: [SABnzbdJob]
}
