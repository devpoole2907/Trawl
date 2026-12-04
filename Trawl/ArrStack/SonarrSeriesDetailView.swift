import SwiftUI
import TipKit

struct SonarrSeriesDetailView: View {
    @Bindable var viewModel: SonarrViewModel
    @Environment(ArrServiceManager.self) private var serviceManager
    @Environment(SyncService.self) private var syncService
    /// Optional: this screen is also reachable from places that do not inject the
    /// SABnzbd manager, in which case Usenet grabs fall back to Arr's own numbers.
    @Environment(SABnzbdServiceManager.self) private var sabnzbdServiceManager: SABnzbdServiceManager?

    // Library mode: look up series by ID from viewModel
    private let seriesId: Int?
    /// Which server issued `seriesId`. See `RadarrMovieDetailView.movieInstanceID`:
    /// Sonarr and Sonarr 4K reuse the same small integers for different shows.
    private let seriesInstanceID: UUID?
    // Blended-library mode: the title, resolved across every server holding it.
    private let mergeKey: ArrMergeKey?
    // Discover mode: series object passed directly
    private let discoverSeries: SonarrSeries?
    private let onAdded: (() async -> Void)?
    /// When `true` the view scrolls to the Import Issues card after appearing.
    /// Set by entry points that navigate here specifically to resolve an import issue.
    private let scrollToImportIssues: Bool
    /// The season Episodes opens on, and scrolls to. Set by Library's Watching
    /// row: the season the viewer's next episode is in.
    private let openAtSeason: Int?
    /// Latches once the season scroll has run, as the import-issue one does.
    @State private var didScrollToSeason = false

    @State private var isFilesExpanded = false
    /// Latches once the import-issue scroll has been performed, so a later queue
    /// refresh cannot pull the page out from under someone already reading it.
    @State private var didScrollToImportIssues = false
    @State private var showEditSheet = false
    @State private var showRootFolderAlert = false
    @State private var rootFolderText = ""
    @State private var selectedEpisodeFileForDeletion: SonarrEpisodeFile?
    @State private var showAddSheet = false
    @State private var importIssueResolution: ArrQueueImportIssueResolution?
    @State private var didAdd = false
    @State private var queueActionInFlightIDs: Set<String> = []
    @State private var pendingQueueAction: ArrDetailPendingQueueAction?
    @State private var showRenameFilesAlert = false
    @State private var showManualImport = false
    @State private var isRenamingFiles = false
    @State private var isDispatchingSeriesSearch = false
    /// Snapshot of the series captured when the sheet opens. Holding a stable value here
    /// (instead of presenting against the live, poll-recomputed `series`) keeps the
    /// interactive-search subtree from re-rendering every poll tick.
    @State private var interactiveSearchSeries: SonarrSeries?
    /// Release picker for one episode or one season, opened from Up Next or the
    /// Episodes section. Separate from `interactiveSearchSeries`, which is the
    /// whole-series picker and is keyed on the series alone.
    @State private var interactiveSearchTarget: InteractiveSearchTarget?
    @State private var isSearchingLatest = false
    @State private var isUpdatingLatestMonitor = false
    @State private var searchingSeasonNumber: Int?

    private struct InteractiveSearchTarget: Identifiable {
        let id = UUID()
        let series: SonarrSeries
        let episode: SonarrEpisode?
        let seasonNumber: Int?
    }
    @State private var bazarrEpisodes: [BazarrEpisode] = []
    @State private var bazarrClientForEpisodes: BazarrAPIClient?
    @State private var castMembers: [TMDbCastMember]?
    @State private var selectedCastMember: CastPersonRoute?
    /// Filmography tap captured while the cast sheet is up; navigation runs after
    /// the sheet dismisses so the push doesn't race the dismissal animation.
    /// Present only on the iPad three-column chrome. When it is, a title picked from
    /// the cast sheet changes what the detail pane is showing rather than stacking a
    /// third screen on top of the second one, with the list the user is picking from
    /// still beside it.
    @Environment(\.selectLibraryTitle) private var selectLibraryTitle
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    /// A short screen - a phone on its side, a folded iPhone Duo. Up Next moves up
    /// beside the title there: under it, the tab bar and the Notifications bar sat
    /// over its Search button until the page was scrolled.
    private var upNextBesideHero: Bool {
        #if os(iOS)
        verticalSizeClass == .compact
        #else
        false
        #endif
    }
    @Environment(\.openMediaInSearch) private var openMediaInSearch
    @State private var pendingCastCredit: TMDbPersonCredit?
    @State private var castCreditMovie: RadarrMovie?
    @State private var castCreditSeries: SonarrSeries?
    /// Which server the server-specific actions act on. Only consulted when the
    /// title is on both; defaults to the first copy.
    @State private var actionInstanceID: UUID?
    /// Which search is waiting on the user to say which server it runs against.
    @State private var pendingServerAction: PendingServerAction?

    /// The two search actions that cannot be sent to both servers at once: HD and
    /// 4K want different releases, into different root folders.
    private enum PendingServerAction: String, Identifiable {
        case automaticSearch
        case interactiveSearch

        var id: String { rawValue }

        var prompt: String {
            switch self {
            case .automaticSearch: "Search which server?"
            case .interactiveSearch: "Pick a release for which server?"
            }
        }
    }

    /// Blended-library init - the title, wherever it lives.
    init(mergeKey: ArrMergeKey, openAtSeason: Int? = nil, viewModel: SonarrViewModel) {
        self.mergeKey = mergeKey
        self.seriesId = nil
        self.seriesInstanceID = nil
        self.scrollToImportIssues = false
        self.openAtSeason = openAtSeason
        self.discoverSeries = nil
        self.viewModel = viewModel
        self.onAdded = nil
    }

    /// Library init - series lives in the ViewModel's loaded library. Kept for
    /// the entry points that only have a library ID: widgets, Siri intents, Seerr
    /// deep links, calendar and wanted rows.
    init(seriesId: Int, instanceID: UUID? = nil, scrollToImportIssues: Bool = false, viewModel: SonarrViewModel) {
        self.seriesId = seriesId
        self.seriesInstanceID = instanceID
        self.scrollToImportIssues = scrollToImportIssues
        self.openAtSeason = nil
        self.mergeKey = nil
        self.discoverSeries = nil
        self.viewModel = viewModel
        self.onAdded = nil
    }

    /// Discover init - series comes from a lookup result, may or may not be in library.
    init(series: SonarrSeries, viewModel: SonarrViewModel, onAdded: (() async -> Void)? = nil) {
        self.discoverSeries = series
        self.mergeKey = nil
        // See `RadarrMovieDetailView`'s discover init: a Sonarr library ID is only
        // meaningful on the server that issued it, so a discover result resolves
        // through `entry`'s TVDB-ID branch rather than an instance-blind ID match.
        self.seriesId = nil
        self.seriesInstanceID = nil
        self.scrollToImportIssues = false
        self.openAtSeason = nil
        self.viewModel = viewModel
        self.onAdded = onAdded
    }

    /// The resolved series: prefer library version (by ID or TVDB ID), fall back to discover object.
    /// Every server's copy of this title.
    ///
    /// A library ID identifies a row on one server, so an ID-based entry point is
    /// resolved to its copy first and then widened to the whole merged entry -
    /// arriving from a widget or a Siri intent lands on the same screen as
    /// tapping the row in the library.
    private var entry: ArrLibraryEntry<SonarrSeries>? {
        let merged = viewModel.mergedEntries()
        if let mergeKey {
            return merged.first { $0.id == mergeKey }
        }
        if let seriesId, let match = merged.first(where: { entry in
            entry.copies.contains {
                $0.id == seriesId && (seriesInstanceID == nil || $0.instanceID == seriesInstanceID)
            }
        }) {
            return match
        }
        if let tvdbId = discoverSeries?.tvdbId {
            return merged.first { $0.copies.contains { $0.tvdbId == tvdbId } }
        }
        return nil
    }

    /// The copy the shared parts of the screen render from. Title, overview,
    /// artwork, cast, network and genres are the same metadata on both servers.
    private var series: SonarrSeries? {
        entry?.primary ?? discoverSeries
    }

    /// The servers holding this title, empty when there is nothing to distinguish.
    private var instanceRefs: [ArrInstanceRef] {
        guard let entry else { return [] }
        return serviceManager.badgeRefs(for: entry)
    }

    /// The copy that server-specific actions act on: search, interactive search,
    /// edit, rename, manual import, episode files.
    private var actionCopy: SonarrSeries? {
        guard let entry else { return discoverSeries }
        if let actionInstanceID, let copy = entry.copy(on: actionInstanceID) { return copy }
        return entry.primary
    }

    /// Whether this series is present in the library, on any server.
    private var isInLibrary: Bool {
        if entry != nil { return true }
        guard let tvdbId = (discoverSeries?.tvdbId ?? series?.tvdbId) else {
            return seriesId != nil || mergeKey != nil
        }
        return viewModel.series.contains { $0.tvdbId == tvdbId }
    }

    /// The library ID of the copy the server-specific work targets. Follows the
    /// action picker, so episodes, files and queue matching stay on the same
    /// server the buttons act on.
    private var resolvedSeriesId: Int? {
        if let copy = actionCopy, entry != nil { return copy.id }
        if let seriesId { return seriesId }
        guard let tvdbId = (discoverSeries?.tvdbId ?? series?.tvdbId) else { return nil }
        return viewModel.series.first { $0.tvdbId == tvdbId }?.id
    }

    /// The server whose copy this view is showing. Everything episode-shaped is
    /// read and loaded against it: episodes belong to one server's series, and the
    /// two servers number theirs from the same sequence.
    private var resolvedInstanceID: UUID? {
        actionCopy?.instanceID ?? series?.instanceID
    }

    /// Identity of the *screen*, from the immutable init inputs only. See
    /// `RadarrMovieDetailView.detailPollKey`: keying the poll loop on the resolved
    /// library ID stopped it dead whenever the title was momentarily absent from
    /// the loaded library, so a freshly added show never showed its download.
    private var detailPollKey: String {
        [
            mergeKey.map(String.init(describing:)) ?? "-",
            seriesId.map(String.init) ?? "-",
            seriesInstanceID?.uuidString ?? "-",
            discoverSeries?.tvdbId.map(String.init) ?? "-"
        ].joined(separator: "|")
    }

    private var episodes: [SonarrEpisode] {
        guard let id = resolvedSeriesId else { return [] }
        return viewModel.episodes(forSeries: id, on: resolvedInstanceID)
    }

    private func bazarrEpisode(for file: SonarrEpisodeFile) -> BazarrEpisode? {
        guard let episode = episodes.first(where: { $0.episodeFileId == file.id }) else { return nil }
        return bazarrEpisodes.first { $0.sonarrEpisodeId == episode.id }
    }

    private var seasonNumbers: [Int] {
        if let s = series?.seasons, !s.isEmpty {
            return s.map(\.seasonNumber).sorted(by: >)
        }
        return Set(episodes.map(\.seasonNumber)).sorted(by: >)
    }
    private var episodeFiles: [SonarrEpisodeFile] {
        guard let id = resolvedSeriesId else { return [] }
        return viewModel.episodeFiles(forSeries: id, on: resolvedInstanceID)
    }
    /// Unified subtitle coverage: Bazarr when it has a profile, otherwise the
    /// embedded subtitle tracks reported by the loaded Sonarr episode files.
    private var seriesSubtitleCoverage: SubtitleCoverage {
        let cachedBazarr = resolvedSeriesId.flatMap { serviceManager.cachedBazarrSeries(forSonarrSeriesId: $0) }
        let files = episodeFiles
        let withSubs = files.filter { !SubtitleCoverage.embeddedLanguages(from: $0.mediaInfo?.subtitles).isEmpty }.count
        return SubtitleCoverage.coverage(
            bazarrSeries: cachedBazarr,
            embeddedSubtitleFileCount: files.isEmpty ? nil : withSubs,
            episodeFileCount: files.count
        )
    }
    /// Union of embedded subtitle languages across the loaded Sonarr episode files.
    private var embeddedSubtitleLanguages: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for file in episodeFiles {
            for lang in SubtitleCoverage.embeddedLanguages(from: file.mediaInfo?.subtitles) where seen.insert(lang).inserted {
                result.append(lang)
            }
        }
        return result
    }
    /// Every server's downloads for this title, matched on `(server, library ID)`.
    /// See `RadarrMovieDetailView.queueItems`: `seriesId` alone is instance-blind,
    /// and keying off `resolvedSeriesId` tied the card to the action picker.
    private var queueItems: [ArrInstanced<ArrQueueItem>] {
        arrDetailQueueItems(
            for: entry,
            fallbackLibraryID: resolvedSeriesId,
            fallbackInstanceID: seriesInstanceID,
            queueRecords: viewModel.queueRecords,
            libraryID: \.seriesId
        )
    }

    private var activeQueueItems: [ArrInstanced<ArrQueueItem>] {
        queueItems.filter { isActiveQueueItem($0.value) }
    }

    private var layoutAnimationKey: Int {
        var hasher = Hasher()
        hasher.combine(series?.status)
        hasher.combine(series?.monitored)
        hasher.combine(isInLibrary)
        hasher.combine(viewModel.queue.count)
        hasher.combine(episodeFiles.count)
        hasher.combine(episodes.count)
        return hasher.finalize()
    }

    private var importIssueQueueItems: [ArrInstanced<ArrQueueItem>] {
        queueItems.filter { !isActiveQueueItem($0.value) && $0.value.isImportIssueQueueItem }
    }

    var body: some View {
        ArrItemDetailView(
            item: series,
            title: series?.title ?? "Series",
            backgroundURL: series?.posterURL ?? series?.fanartURL
        ) { series in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .center, spacing: 20) {
                        if upNextBesideHero, isInLibrary, showsUpNext {
                            HStack(alignment: .top, spacing: 16) {
                                heroSection(series)
                                    .frame(maxWidth: .infinity)
                                upNextCard(series)
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, 8)
                            }
                        } else {
                            heroSection(series)
                        }
                        cardsSection(series)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 44)
                    .frame(maxWidth: 720)
                    .frame(maxWidth: .infinity)
                }
                // Keyed on the issue count, not on a constant: the queue arrives
                // from a network fetch *after* this view first renders, so at
                // appear `importIssueQueueItems` is always empty and the card the
                // hint names does not exist yet. A constant id runs the task once,
                // against that empty queue, and never again - which is to say the
                // hint was never honoured at all. The count moving 0 -> n is the
                // card appearing, and is the only moment there is anything to
                // scroll to.
                .task(id: importIssueQueueItems.count) {
                    guard scrollToImportIssues, !didScrollToImportIssues,
                          !importIssueQueueItems.isEmpty else { return }
                    // Allow the layout to settle before scrolling.
                    try? await Task.sleep(for: .milliseconds(350))
                    // A cancelled sleep means the count moved again; the
                    // replacement task will scroll, so leave the latch alone.
                    guard !Task.isCancelled else { return }
                    didScrollToImportIssues = true
                    withAnimation { proxy.scrollTo("importIssues", anchor: .top) }
                }
                // Keyed on whether Episodes has anything to show: like the import
                // issues above, it is empty when the screen first renders.
                .task(id: seasonNumbers.contains(openAtSeason ?? -1)) {
                    guard let openAtSeason, !didScrollToSeason,
                          seasonNumbers.contains(openAtSeason) else { return }
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    didScrollToSeason = true
                    withAnimation { proxy.scrollTo("episodes", anchor: .top) }
                }
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: layoutAnimationKey)
        .task(id: "trawl-tip-detail-opened") {
            // Previews render this view repeatedly while you edit them; counting
            // those would hand the quick-actions tip its three openings without a
            // user ever opening anything.
            #if DEBUG
            guard !ArrPreviewRuntime.isActive else { return }
            #endif
            await TrawlTipEvents.libraryDetailOpened.donate()
        }
        .task(id: sabnzbdServiceManager?.activeProfileID) {
            guard let sabnzbdServiceManager else { return }
            await sabnzbdServiceManager.refresh()
            sabnzbdServiceManager.startPolling()
        }
        .task(id: series?.tvdbId) {
            castMembers = nil
            guard let series else { return }
            let resolver = ArrMediaLookupResolver(serviceManager: serviceManager)
            guard let tmdbId = await resolver.tmdbId(forSeries: series) else { return }
            castMembers = try? await TMDbClient().tvCredits(tmdbId: tmdbId).cast
        }
        .sheet(item: $selectedCastMember, onDismiss: completeCastCreditNavigation) { route in
            CastPersonSheet(route: route, onSelectCredit: { pendingCastCredit = $0 })
        }
        .navigationDestination(item: $castCreditMovie) { creditMovie in
            RadarrMovieDetailView(movie: creditMovie, viewModel: RadarrViewModel(serviceManager: serviceManager))
                .environment(syncService)
        }
        .navigationDestination(item: $castCreditSeries) { creditSeries in
            SonarrSeriesDetailView(series: creditSeries, viewModel: viewModel)
                .environment(syncService)
        }
        .refreshable {
            await refreshSeriesDetailState()
            await sabnzbdServiceManager?.refresh()
            if let bazarrClientForEpisodes, let id = resolvedSeriesId {
                bazarrEpisodes = (try? await bazarrClientForEpisodes.getEpisodes(seriesIds: [id])) ?? []
            }
        }
        .toolbar { toolbarContent }
        .confirmationDialog(
            pendingServerAction?.prompt ?? "",
            isPresented: Binding(
                get: { pendingServerAction != nil },
                set: { if !$0 { pendingServerAction = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingServerAction
        ) { action in
            ForEach(serverChoices, id: \.ref.id) { choice in
                Button(serviceManager.scopeLabel(for: choice.ref)) {
                    act(on: choice.copy) {
                        switch action {
                        case .automaticSearch: performAutomaticSearch(choice.copy)
                        case .interactiveSearch: interactiveSearchSeries = choice.copy
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Change Root Folder", isPresented: $showRootFolderAlert) {
            TextField("Root folder", text: $rootFolderText)
            Button("Move Existing Files") {
                if let series = actionCopy {
                    Task { await updateSeriesRootFolder(series, moveFiles: true) }
                }
            }
            Button("Update Only") {
                if let series = actionCopy {
                    Task { await updateSeriesRootFolder(series, moveFiles: false) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter the root folder Sonarr should use for this series.")
        }
        .task(id: "\(detailPollKey)-\(serviceManager.activeBazarrProfileID?.uuidString ?? "nil")") {
            // The library comes first: a show added moments ago is not in the
            // preloaded copy yet, and until it lands there is no library ID to
            // load episodes for and nothing to match the queue against.
            await viewModel.loadSeries(maxAge: ArrLibraryCachePolicy.appearMaxAge)
            bazarrEpisodes = []
            bazarrClientForEpisodes = serviceManager.activeBazarrEntry?.client
            if let bazarrClientForEpisodes, let id = resolvedSeriesId {
                bazarrEpisodes = (try? await bazarrClientForEpisodes.getEpisodes(seriesIds: [id])) ?? []
            }

            var currentViewModel = viewModel
            await loadEpisodeState(on: currentViewModel)
            var knownQueueIds = Set(currentViewModel.queueRecords.map(\.id))
            do {
                while true {
                    try Task.checkCancellation()

                    if viewModel !== currentViewModel {
                        currentViewModel = viewModel
                        knownQueueIds = Set(currentViewModel.queueRecords.map(\.id))
                    }

                    await currentViewModel.loadQueue()
                    try Task.checkCancellation()

                    let currentIds = Set(currentViewModel.queueRecords.map(\.id))
                    let hasActiveOrIssueItems = queueItems.contains {
                        isActiveQueueItem($0.value) || $0.value.isImportIssueQueueItem
                    }

                    if currentIds != knownQueueIds || hasActiveOrIssueItems {
                        await loadEpisodeState(on: currentViewModel)
                        try Task.checkCancellation()
                        await currentViewModel.loadSeries()
                        try Task.checkCancellation()
                    }
                    knownQueueIds = currentIds

                    // Adaptive polling: fast (2s) if active/import-issue items, slow (30s) otherwise
                    let pollInterval = hasActiveOrIssueItems ? 2 : 30

                    try await Task.sleep(for: .seconds(pollInterval))
                }
            } catch is CancellationError {
                // task was cancelled - exit cleanly
            } catch {
                // ignore transient errors; the .task will restart if id changes
            }
        }
        .sheet(isPresented: $showEditSheet) {
            if let series = actionCopy, isInLibrary {
                SonarrEditSeriesSheet(viewModel: viewModel, series: series)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .sheet(
            item: $interactiveSearchSeries,
            onDismiss: {
                Task { await refreshSeriesDetailState() }
            }
        ) { series in
            SonarrInteractiveSearchSheet(viewModel: viewModel, series: series)
        }
        .sheet(
            item: $interactiveSearchTarget,
            onDismiss: {
                Task { await refreshSeriesDetailState() }
            }
        ) { target in
            SonarrInteractiveSearchSheet(
                viewModel: viewModel,
                series: target.series,
                episode: target.episode,
                seasonNumber: target.seasonNumber
            )
        }
        .sheet(item: $importIssueResolution) { resolution in
            ArrQueueImportIssueResolutionSheet(
                resolution: resolution,
                serviceManager: serviceManager,
                onImportCompleted: {
                    if let id = resolvedSeriesId {
                        await viewModel.loadQueue()
                        await viewModel.loadEpisodes(for: id, instanceID: resolvedInstanceID)
                        await viewModel.loadEpisodeFiles(for: id, instanceID: resolvedInstanceID)
                    } else {
                        await viewModel.loadQueue()
                    }
                }
            )
        }
        .sheet(isPresented: $showManualImport, onDismiss: { Task { await refreshSeriesDetailState() } }) {
            if let series = actionCopy, let path = series.path {
                NavigationStack {
                    LibraryImportScanView(
                        path: path,
                        service: .sonarr,
                        serviceManager: serviceManager,
                        instanceID: series.instanceID,
                        libraryItemID: series.id,
                        showsCloseButton: true,
                        kind: .manual
                    )
                }
                .macSheetSizing()
            }
        }
        .sheet(isPresented: $showAddSheet) {
            if let series {
                SonarrAddToLibrarySheet(
                    viewModel: viewModel,
                    series: series,
                    onAdded: {
                        didAdd = true
                        await onAdded?()
                    }
                )
            }
        }
        .alert("Delete Episode File?", isPresented: episodeFileDeleteBinding) {
            Button("Delete", role: .destructive) {
                if let file = selectedEpisodeFileForDeletion {
                    selectedEpisodeFileForDeletion = nil
                    Task {
                        let didDelete = await viewModel.deleteEpisodeFile(id: file.id, instanceID: resolvedInstanceID)
                        if didDelete {
                            InAppNotificationCenter.shared.showSuccess(title: "File Deleted", message: "The episode file has been removed.")
                        } else if let error = viewModel.error, !error.isEmpty {
                            InAppNotificationCenter.shared.showError(title: "Delete Failed", message: error)
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                selectedEpisodeFileForDeletion = nil
            }
        } message: {
            Text("This removes the selected episode file from Sonarr.")
        }
        .alert(
            pendingQueueAction?.searchAgain != nil ? "Blocklist and Search?"
                : pendingQueueAction?.blocklist == true ? "Blocklist Queue Item?" : "Remove Queue Item?",
            isPresented: pendingQueueActionPresented
        ) {
            Button(
                pendingQueueAction?.searchAgain != nil ? "Blocklist and Search"
                    : pendingQueueAction?.blocklist == true ? "Blocklist" : "Remove",
                role: .destructive
            ) {
                guard let pendingQueueAction else { return }
                let action = pendingQueueAction
                self.pendingQueueAction = nil
                Task {
                    await handleQueueIssueAction(
                        id: action.itemID,
                        instanceID: action.instanceID,
                        blocklist: action.blocklist,
                        searchAgain: action.searchAgain
                    )
                }
            }
            Button("Cancel", role: .cancel) {
                pendingQueueAction = nil
            }
        } message: {
            Text(
                pendingQueueAction?.searchAgain != nil
                    ? "This removes \"\(pendingQueueAction?.title ?? "this item")\", adds it to Sonarr's blocklist and searches for another release."
                    : pendingQueueAction?.blocklist == true
                    ? "This will remove \"\(pendingQueueAction?.title ?? "this item")\" from the queue and add it to Sonarr's blocklist."
                    : "This will remove \"\(pendingQueueAction?.title ?? "this item")\" from the Sonarr queue."
            )
        }
    }

    // MARK: - Hero

    private func heroSection(_ series: SonarrSeries) -> some View {
        ArrDetailHeaderView(
            title: series.title,
            posterURL: series.posterURL,
            iconName: "tv",
            iconColor: .purple,
            networkOrStudio: series.network,
            year: series.year,
            runtime: series.runtime,
            badges: series.detailBadges(context: ArrBadgeContext(
                // Keep the badge on the same server-scoped queue rows as the
                // current-download card; library IDs are not global in a pair.
                queue: queueItems.map(\.value),
                isInLibrary: isInLibrary,
                hasBazarr: serviceManager.hasAnyConnectedBazarrInstance,
                subtitleCoverage: seriesSubtitleCoverage
            )),
            genres: series.genres ?? []
        )
        .overlay(alignment: .topTrailing) {
            // Says at a glance which servers hold this title, before any card is
            // read. Absent entirely when only one Sonarr is configured.
            ArrInstanceBadgeRow(refs: instanceRefs, style: .prominent)
                .padding(.top, 8)
                .padding(.trailing, 8)
        }
    }

    /// The servers this title is on, paired with the copy each one holds. Empty
    /// when there is nothing to choose between, which is what every call site
    /// below uses to decide whether to ask at all.
    private var serverChoices: [(ref: ArrInstanceRef, copy: SonarrSeries)] {
        guard let entry, entry.isOnMultipleInstances, instanceRefs.count == entry.copies.count else { return [] }
        return Array(zip(instanceRefs, entry.copies)).map { (ref: $0.0, copy: $0.1) }
    }

    /// Points the server-scoped state at one copy and then runs the action, so the
    /// sheet or alert that follows opens against the server just chosen.
    private func act(on copy: SonarrSeries, _ perform: () -> Void) {
        actionInstanceID = copy.instanceID
        perform()
    }

    /// A toolbar item that has to name a server when there are two. With one
    /// server it stays a plain button - there is nothing to disambiguate and a
    /// submenu would be a tap for nothing.
    @ViewBuilder
    private func serverScopedMenuItem(
        title: String,
        systemImage: String,
        choiceLabel: @escaping (ArrInstanceRef, SonarrSeries) -> String = { ref, _ in ref.shortLabel },
        isEnabled: Bool = true,
        perform: @escaping (SonarrSeries) -> Void
    ) -> some View {
        let choices = serverChoices
        if choices.isEmpty {
            if let series = actionCopy {
                Button {
                    act(on: series) { perform(series) }
                } label: {
                    Label(title, systemImage: systemImage)
                }
                .disabled(!isEnabled)
            }
        } else {
            Menu {
                ForEach(choices, id: \.ref.id) { choice in
                    Button(choiceLabel(choice.ref, choice.copy)) {
                        act(on: choice.copy) { perform(choice.copy) }
                    }
                }
            } label: {
                Label(title, systemImage: systemImage)
            }
            .disabled(!isEnabled)
        }
    }

    private func completeCastCreditNavigation() {
        guard let credit = pendingCastCredit else { return }
        pendingCastCredit = nil
        Task {
            let resolver = ArrMediaLookupResolver(serviceManager: serviceManager)
            if credit.isMovie {
                if let resolved = await resolver.resolveMovie(tmdbId: credit.id) {
                    if let selectLibraryTitle {
                        if serviceManager.calendarViewModel?.radarrMovies.contains(where: { $0.tmdbId == resolved.tmdbId }) == true {
                            selectLibraryTitle(resolved.mergeKey)
                        } else {
                            openMediaInSearch?(.movieLookup(resolved))
                        }
                    } else {
                        castCreditMovie = resolved
                    }
                } else {
                    InAppNotificationCenter.shared.showError(
                        title: "Couldn't Open Title",
                        message: "Radarr couldn't find \"\(credit.displayTitle)\"."
                    )
                }
            } else {
                if let resolved = await resolver.resolveSeries(tmdbId: credit.id) {
                    if let selectLibraryTitle {
                        if viewModel.series.contains(where: { $0.tvdbId == resolved.tvdbId }) {
                            selectLibraryTitle(resolved.mergeKey)
                        } else {
                            openMediaInSearch?(.seriesLookup(resolved))
                        }
                    } else {
                        castCreditSeries = resolved
                    }
                } else {
                    InAppNotificationCenter.shared.showError(
                        title: "Couldn't Open Title",
                        message: "Sonarr couldn't find \"\(credit.displayTitle)\"."
                    )
                }
            }
        }
    }

    /// Offers the server that does not have this series yet - the Sonarr twin of
    /// `RadarrMovieDetailView.addToOtherServerCard`, and there for the same reason:
    /// `isInLibrary` is true when *any* server holds the show, so with a pair
    /// configured there was no route to put it on the other one.
    @ViewBuilder
    private var addToOtherServerCard: some View {
        ForEach(missingInstances, id: \.id) { ref in
            Button {
                showAddSheet = true
            } label: {
                Label("Add to \(serviceManager.scopeLabel(for: ref))", systemImage: "plus.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private var missingInstances: [ArrInstanceRef] {
        guard let entry else { return [] }
        let refs = serviceManager.refs(for: .sonarr)
        guard refs.count > 1 else { return [] }
        return entry.instancesMissingThis(from: refs)
    }

    /// Ordered by how often each part is used, not by how a media page usually
    /// reads. Checking for the newest episode and getting it is the common visit,
    /// so Up Next, the searches and the episodes come first; overview, ratings, cast
    /// and the other services' cards are reference material and follow. Movie detail
    /// uses the same order (see `RadarrMovieDetailView.cardsSection`).
    @ViewBuilder
    private func cardsSection(_ series: SonarrSeries) -> some View {
        if !isInLibrary {
            Button {
                showAddSheet = true
            } label: {
                Label("Add to Sonarr", systemImage: "plus.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16))
        }

        if isInLibrary, showsUpNext, !upNextBesideHero {
            upNextCard(series)
        }

        if isInLibrary {
            seriesSearchCard(series)
            addToOtherServerCard
        }

        // What is happening right now beats anything about the show itself.
        if !activeQueueItems.isEmpty {
            ArrDetailQueueCard(items: activeQueueItems) { item in
                ArrDetailQueueItemRow(
                    item: item.value,
                    instanceID: item.instance.id,
                    isRemoving: queueActionInFlightIDs.contains(item.id),
                    onSetPendingAction: { pendingQueueAction = $0 }
                )
            }
        }

        if !importIssueQueueItems.isEmpty {
            ArrDetailImportIssuesCard(
                items: importIssueQueueItems,
                initiallyExpanded: scrollToImportIssues
            ) { item in
                ArrDetailQueueIssueRow(
                    item: item.value,
                    instanceID: item.instance.id,
                    rootFolderPath: series.rootFolderPath,
                    service: .sonarr,
                    libraryItemID: resolvedSeriesId,
                    editNoun: "Series",
                    isRemoving: queueActionInFlightIDs.contains(item.id),
                    isInLibrary: isInLibrary,
                    onEdit: { showEditSheet = true },
                    onSetResolution: { importIssueResolution = $0 },
                    onSetPendingAction: { pendingQueueAction = $0 },
                    onCheckAgain: { Task { await checkImportAgain(item) } }
                )
            }
            .id("importIssues")
        }

        if isInLibrary {
            let numbers = seasonNumbers
            if numbers.isEmpty && viewModel.isLoadingEpisodes {
                loadingCard
            } else if !numbers.isEmpty {
                episodesSection(series, seasonNumbers: numbers)
                    .id("episodes")
            }
        }

        // MARK: About the show

        if let overview = series.overview, !overview.isEmpty {
            ArrDetailOverviewCard(text: overview)
        }

        if let ratings = series.ratings {
            ratingsCard(ratings)
        }

        if let castMembers, !castMembers.isEmpty {
            CastShelfView(
                items: castMembers.prefix(20).map(CastShelfItem.init),
                onSelect: { selectedCastMember = $0.destination }
            )
        }

        // MARK: Across your services

        JellyfinMediaAvailabilityCard(
            media: .series(
                title: series.title,
                year: series.year,
                tvdbId: series.tvdbId,
                tmdbId: nil,
                imdbId: series.imdbId,
                totalEpisodes: series.statistics?.episodeCount
            )
        )

        if let tvdbId = series.tvdbId {
            SeerrMediaRequestCard(media: .series(tvdbId: tvdbId, title: series.title))
        }

        if isInLibrary {
            BazarrSubtitleStatusCard(media: .series(
                seriesId: series.id,
                title: series.title,
                embeddedLanguages: embeddedSubtitleLanguages,
                episodeFileCount: episodeFiles.count
            ))
        }

        // MARK: Library bookkeeping

        if isInLibrary {
            statsCard(series)
        }

        if isInLibrary, !episodeFiles.isEmpty {
            episodeFilesCard
        }

        if let alternateTitles = series.alternateTitles, !alternateTitles.isEmpty {
            ArrDetailAlternateTitlesCard(titles: alternateTitles.map { title in
                (
                    title: title.title ?? "Untitled",
                    subtitle: title.seasonNumber.map { n in n == 0 ? "Specials" : "Season \(n)" }
                )
            })
        }
    }

    // MARK: - Up Next

    private var latestEpisode: SonarrEpisode? {
        SonarrEpisodeProgress.latestAired(in: episodes, now: .now)
    }

    private var nextEpisode: SonarrEpisode? {
        SonarrEpisodeProgress.nextToAir(in: episodes, now: .now)
    }

    private var latestEpisodeState: SonarrEpisodeState? {
        latestEpisode.map { SonarrEpisodeProgress.state(of: $0, queue: queueItems, now: .now) }
    }

    /// Hidden when there is nothing to act on or look forward to: an ended show
    /// with its last episode on disk, or a series with no episodes loaded.
    private var showsUpNext: Bool {
        guard latestEpisode != nil || nextEpisode != nil else { return false }
        if nextEpisode == nil, latestEpisodeState == .onDisk,
           series?.status?.lowercased() == "ended" {
            return false
        }
        return true
    }

    private func upNextCard(_ series: SonarrSeries) -> some View {
        let latest = latestEpisode
        let quality = latest.flatMap { episode in
            episodeFiles.first { $0.id == episode.episodeFileId }?.quality?.quality?.name
        }
        return SonarrUpNextCard(
            latest: latest,
            next: nextEpisode,
            latestState: latestEpisodeState,
            qualityName: quality,
            isSearching: isSearchingLatest,
            isUpdatingMonitor: isUpdatingLatestMonitor,
            onSearch: { episode in
                guard !isSearchingLatest else { return }
                isSearchingLatest = true
                Task {
                    await searchEpisodeWithFeedback(episode)
                    isSearchingLatest = false
                    await viewModel.loadQueue()
                }
            },
            onPickRelease: { episode in
                guard let copy = actionCopy else { return }
                interactiveSearchTarget = InteractiveSearchTarget(series: copy, episode: episode, seasonNumber: nil)
            },
            onMonitor: { episode in
                guard !isUpdatingLatestMonitor else { return }
                isUpdatingLatestMonitor = true
                Task {
                    await viewModel.toggleEpisodeMonitored(episode)
                    isUpdatingLatestMonitor = false
                }
            },
            episodeDestination: { episode in
                SonarrEpisodeSearchView(
                    viewModel: viewModel,
                    series: actionCopy ?? series,
                    episode: episode,
                    bazarrEpisode: bazarrEpisodes.first { $0.sonarrEpisodeId == episode.id },
                    bazarrClient: bazarrClientForEpisodes,
                    onBazarrEpisodeUpdated: { updated in
                        guard let updated else { return }
                        replaceBazarrEpisode(updated)
                    }
                )
            }
        )
    }

    // MARK: - Episodes

    private func episodesSection(_ series: SonarrSeries, seasonNumbers: [Int]) -> some View {
        SonarrSeriesEpisodesSection(
            viewModel: viewModel,
            series: actionCopy ?? series,
            seasonNumbers: seasonNumbers,
            initialSeason: openAtSeason,
            episodes: episodes,
            bazarrEpisodes: bazarrEpisodes,
            bazarrClient: bazarrClientForEpisodes,
            onBazarrEpisodeUpdated: { updated in
                guard let updated else { return }
                replaceBazarrEpisode(updated)
            },
            isSearchingSeason: searchingSeasonNumber != nil,
            onSearchSeason: { seasonNumber, count in
                guard let id = resolvedSeriesId, searchingSeasonNumber == nil else { return }
                searchingSeasonNumber = seasonNumber
                Task {
                    await searchSeasonWithFeedback(seriesId: id, seasonNumber: seasonNumber, episodeCount: count)
                    searchingSeasonNumber = nil
                }
            },
            onPickSeasonRelease: { seasonNumber in
                guard let copy = actionCopy else { return }
                interactiveSearchTarget = InteractiveSearchTarget(series: copy, episode: nil, seasonNumber: seasonNumber)
            },
            seasonDestination: { seasonNum in
                let seasonEpisodes = episodes.filter { $0.seasonNumber == seasonNum }
                SonarrSeasonSearchView(
                    viewModel: viewModel,
                    series: actionCopy ?? series,
                    seasonNumber: seasonNum,
                    episodes: seasonEpisodes.sorted { $0.episodeNumber < $1.episodeNumber },
                    bazarrEpisodes: bazarrEpisodes.filter { $0.season == seasonNum },
                    bazarrClient: bazarrClientForEpisodes,
                    onBazarrEpisodesUpdated: { updatedEpisodes in
                        replaceBazarrEpisodes(updatedEpisodes, forSeason: seasonNum)
                    }
                )
            }
        )
    }

    private func replaceBazarrEpisode(_ episode: BazarrEpisode) {
        bazarrEpisodes.removeAll { $0.sonarrEpisodeId == episode.sonarrEpisodeId }
        bazarrEpisodes.append(episode)
        bazarrEpisodes.sort { ($0.season, $0.episode) < ($1.season, $1.episode) }
    }

    // MARK: - Stats card

    /// Season count is metadata and identical on both servers; episode counts and
    /// disk usage are not. On a pair each server gets its own Episodes cell, so a
    /// series complete in HD and half-grabbed in 4K reads as exactly that instead
    /// of averaging into a number true of neither.
    @ViewBuilder
    private func statsCard(_ series: SonarrSeries) -> some View {
        if let entry, entry.isOnMultipleInstances, instanceRefs.count == entry.copies.count {
            // Two rows rather than one. A pair needs episode counts, disk usage and
            // completion *per server* - more cells than a single row can hold, and
            // dropping the last two would tell the user less about two servers than
            // this same card tells them about one.
            let pairs = Array(zip(instanceRefs, entry.copies))
            VStack(spacing: 12) {
                HStack(spacing: 0) {
                    statCell(value: "\(series.statistics?.seasonCount ?? 0)", label: "Seasons")
                    ForEach(pairs, id: \.0.id) { ref, copy in
                        cardDivider
                        let files = copy.statistics?.episodeFileCount ?? 0
                        let total = copy.statistics?.episodeCount ?? 0
                        statCell(value: "\(files)/\(total)", label: "\(ref.shortLabel) Episodes")
                    }
                    cardDivider
                    VStack(spacing: 4) {
                        ArrAvailabilityPill(
                            availableTiers: availableTiers,
                            showsTiers: !instanceRefs.isEmpty,
                            unavailableStatus: "Not downloaded"
                        )
                        Text("Library")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    // Natural width, so the numeric cells share the remainder rather
                    // than every cell taking an equal share and clipping the longest
                    // label to "Available H...".
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                }
                Divider().padding(.horizontal, 12)
                HStack(spacing: 0) {
                    ForEach(pairs, id: \.0.id) { ref, copy in
                        let size = copy.statistics?.sizeOnDisk ?? 0
                        statCell(
                            value: size > 0 ? ByteFormatter.format(bytes: size) : "-",
                            label: "\(ref.shortLabel) on Disk"
                        )
                        cardDivider
                    }
                    ForEach(Array(pairs.enumerated()), id: \.element.0.id) { index, pair in
                        let files = pair.1.statistics?.episodeFileCount ?? 0
                        let total = pair.1.statistics?.episodeCount ?? 0
                        statCell(
                            value: total > 0 ? "\(Int(Double(files) / Double(total) * 100))%" : "-",
                            label: "\(pair.0.shortLabel) Complete"
                        )
                        if index < pairs.count - 1 { cardDivider }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        } else {
            HStack(spacing: 0) {
                if let stats = series.statistics {
                    statCell(value: "\(stats.seasonCount ?? 0)", label: "Seasons")
                    cardDivider
                    let files = stats.episodeFileCount ?? 0
                    let total = stats.episodeCount ?? 0
                    statCell(value: "\(files)/\(total)", label: "Episodes")
                    if let size = stats.sizeOnDisk, size > 0 {
                        cardDivider
                        statCell(value: ByteFormatter.format(bytes: size), label: "On Disk")
                    }
                    if total > 0 {
                        cardDivider
                        statCell(value: "\(Int(Double(files) / Double(total) * 100))%", label: "Complete")
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    /// A series counts as available on a server once that server holds any
    /// episode file - the 4K library has started it, and the per-server episode
    /// cells beside the pill carry how far along each one is.
    private var availableTiers: [ArrQualityTier] {
        entry?.availableTiers(from: instanceRefs) { ($0.statistics?.episodeFileCount ?? 0) > 0 } ?? []
    }

    /// Summed across servers: a series held in both HD and 4K is using both.
    private var totalSeriesSizeOnDisk: Int64 {
        entry?.copies.reduce(Int64(0)) { $0 + ($1.statistics?.sizeOnDisk ?? 0) } ?? 0
    }

    // MARK: - Search card

    private func seriesSearchCard(_ series: SonarrSeries) -> some View {
        seriesSearchButtons(series)
    }

    /// Extracted so the direct (one server) and chosen-server paths cannot drift.
    private func performAutomaticSearch(_ series: SonarrSeries) {
        guard !isDispatchingSeriesSearch else { return }
        let seriesId = series.id
        if let loadedEpisodes = Optional(viewModel.episodes(forSeries: seriesId, on: series.instanceID)),
           !loadedEpisodes.isEmpty,
           !loadedEpisodes.contains(where: { $0.monitored == true }) {
            InAppNotificationCenter.shared.showError(
                title: "Nothing Monitored",
                message: "No episodes in \(series.title) are monitored, so Sonarr has nothing to search. Monitor episodes first or use Interactive Search."
            )
            return
        }
        isDispatchingSeriesSearch = true
        Task {
            let didStart = await viewModel.searchSeries(seriesId: seriesId)
            isDispatchingSeriesSearch = false
            if !didStart, let error = viewModel.error, !error.isEmpty {
                InAppNotificationCenter.shared.showError(title: "Search Failed", message: error)
            } else if didStart {
                // This flow has no in-view feedback card, so show the banner here -
                // the view model itself only logs silently now to avoid duplicate
                // banners for flows (like the season view) that do have a card.
                InAppNotificationCenter.shared.showSuccess(
                    title: "Search Queued",
                    message: "\(series.title) was sent to Sonarr for automatic search."
                )
            }
        }
    }

    private func seriesSearchButtons(_ series: SonarrSeries) -> some View {
        VStack(spacing: 10) {
            Button {
                // With two servers the choice is made here rather than held as a
                // mode: HD and 4K want different releases, and the answer is only
                // obvious at the moment of asking.
                if serverChoices.isEmpty {
                    performAutomaticSearch(series)
                } else {
                    pendingServerAction = .automaticSearch
                }
            } label: {
                ArrSearchActionRow(
                    title: "Automatic Search",
                    subtitle: "Search all monitored episodes",
                    systemImage: "magnifyingglass",
                    isLoading: isDispatchingSeriesSearch
                )
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .disabled(isDispatchingSeriesSearch)

            Button {
                if serverChoices.isEmpty {
                    interactiveSearchSeries = series
                } else {
                    pendingServerAction = .interactiveSearch
                }
            } label: {
                ArrSearchActionRow(
                    title: "Interactive Search",
                    subtitle: "Pick a release",
                    systemImage: "person.fill",
                    trailingSystemImage: "arrow.up.forward.square"
                )
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
        }
    }

    private var cardDivider: some View {
        Rectangle().fill(.separator).frame(width: 0.5, height: 26)
    }

    private func statCell(value: String, label: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func ratingsCard(_ ratings: ArrRatings) -> some View {
        let items: [(String, String)] = [
            ratings.value.map { ("Rating", String(format: "%.1f", $0)) },
            ratings.votes.map { ("Votes", "\($0)") }
        ].compactMap { $0 }

        if !items.isEmpty {
            HStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    VStack(spacing: 2) {
                        Text(item.1)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Text(item.0)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)

                    if index < items.count - 1 {
                        Rectangle().fill(.separator).frame(width: 0.5, height: 26)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func isActiveQueueItem(_ item: ArrQueueItem) -> Bool {
        let torrent = arrDetailLinkedTorrent(for: item.downloadId, in: syncService.torrents)
        let sabJob = arrDetailLinkedSABJob(for: item.downloadId, in: arrDetailSABJobs(from: sabnzbdServiceManager))
        return arrDetailIsActiveQueueItem(item, linkedTorrent: torrent, linkedSABJob: sabJob)
    }

    private func handleQueueIssueAction(id: Int, instanceID: UUID?, blocklist: Bool, searchAgain: ArrQueueItem? = nil) async {
        let actionID = "\(instanceID?.uuidString ?? "unscoped"):\(id)"
        queueActionInFlightIDs.insert(actionID)
        defer { queueActionInFlightIDs.remove(actionID) }

        let wasRemoved = await viewModel.removeQueueItem(id: id, instanceID: instanceID, blocklist: blocklist)

        if wasRemoved {
            if blocklist {
                await serviceManager.loadBlocklist()
            }
            if let searchAgain, let instanceID {
                do {
                    try await serviceManager.searchAgain(for: searchAgain, service: .sonarr, instanceID: instanceID)
                    InAppNotificationCenter.shared.showSuccess(title: "Blocklisted", message: "Searching for another release.")
                } catch {
                    InAppNotificationCenter.shared.showError(title: "Search Failed", message: error.localizedDescription)
                }
                return
            }
            InAppNotificationCenter.shared.showSuccess(
                title: blocklist ? "Blocked" : "Removed",
                message: blocklist
                    ? "The queue item was removed and blocklisted."
                    : "The queue item was removed from Sonarr."
            )
        } else if let error = viewModel.error, !error.isEmpty {
            InAppNotificationCenter.shared.showError(title: "Queue Action Failed", message: error)
        }
    }

    /// The issue card's Check Again: the server retries the import, then the
    /// queue is re-read to say whether it went through.
    private func checkImportAgain(_ record: ArrInstanced<ArrQueueItem>) async {
        queueActionInFlightIDs.insert(record.id)
        defer { queueActionInFlightIDs.remove(record.id) }
        do {
            try await serviceManager.checkImportsAgain(service: .sonarr, instanceID: record.instance.id)
        } catch {
            InAppNotificationCenter.shared.showError(title: "Check Failed", message: error.localizedDescription)
            return
        }
        await viewModel.loadQueue()
        let stillStuck = importIssueQueueItems.contains { $0.id == record.id }
        if stillStuck {
            InAppNotificationCenter.shared.showError(title: "Still Not Imported", message: "Sonarr checked again and couldn’t import it.")
        } else {
            InAppNotificationCenter.shared.showSuccess(title: "Imported", message: record.value.title ?? "The download was imported.")
        }
    }

    private var pendingQueueActionPresented: Binding<Bool> {
        Binding(
            get: { pendingQueueAction != nil },
            set: { if !$0 { pendingQueueAction = nil } }
        )
    }

    // MARK: - Loading card

    private var loadingCard: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("Loading episodes…").font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func replaceBazarrEpisodes(_ updatedEpisodes: [BazarrEpisode], forSeason seasonNumber: Int) {
        bazarrEpisodes.removeAll { $0.season == seasonNumber }
        bazarrEpisodes.append(contentsOf: updatedEpisodes)
        bazarrEpisodes.sort {
            if $0.season == $1.season {
                return $0.episode < $1.episode
            }
            return $0.season < $1.season
        }
    }

    // MARK: - Search actions

    private func searchEpisodeWithFeedback(_ episode: SonarrEpisode) async {
        await viewModel.searchEpisode(episode)
        if let error = viewModel.error, !error.isEmpty {
            InAppNotificationCenter.shared.showError(title: "Search Failed", message: error)
        } else {
            InAppNotificationCenter.shared.showSuccess(
                title: "Search Queued",
                message: "\(episode.title ?? episode.episodeIdentifier) – search sent to indexers."
            )
        }
    }

    private func updateSeriesRootFolder(_ series: SonarrSeries, moveFiles: Bool) async {
        let rootFolderPath = rootFolderText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rootFolderPath.isEmpty else { return }
        guard let qualityProfileId = series.qualityProfileId else {
            InAppNotificationCenter.shared.showError(title: "Update Failed", message: "Series quality profile is missing.")
            return
        }

        _ = await viewModel.updateSeries(
            series,
            monitored: series.monitored ?? false,
            qualityProfileId: qualityProfileId,
            seriesType: series.seriesType ?? "standard",
            seasonFolder: series.seasonFolder ?? true,
            rootFolderPath: rootFolderPath,
            tags: series.tags ?? [],
            moveFiles: moveFiles
        )
    }

    private func renameSeriesFiles() async {
        guard let series = actionCopy,
              let client = serviceManager.sonarrClient(owning: series) else { return }
        isRenamingFiles = true
        defer { isRenamingFiles = false }
        do {
            _ = try await client.renameSeriesFiles(seriesId: series.id)
            InAppNotificationCenter.shared.showSuccess(
                title: "Rename Queued",
                message: "Sonarr is renaming the episode files in the background."
            )
        } catch {
            InAppNotificationCenter.shared.showError(title: "Rename Failed", message: error.localizedDescription)
        }
    }

    /// Loads episodes and files for the resolved copy, and does nothing when the
    /// title has not landed in the library yet. Separate from the poll loop so a
    /// missing library ID skips the episode load rather than the whole task.
    private func loadEpisodeState(on model: SonarrViewModel) async {
        guard let id = resolvedSeriesId else { return }
        await model.loadEpisodes(for: id, instanceID: resolvedInstanceID)
        await model.loadEpisodeFiles(for: id, instanceID: resolvedInstanceID)
    }

    private func refreshSeriesDetailState() async {
        // Library first, so a title added moments ago resolves an ID before the
        // episode load below asks for one. The queue is loaded either way: it is
        // what the download card renders from and does not depend on that ID.
        await viewModel.loadSeries()
        await viewModel.loadQueue()
        await loadEpisodeState(on: viewModel)
    }

    private func searchSeasonWithFeedback(seriesId: Int, seasonNumber: Int, episodeCount: Int) async {
        await viewModel.searchSeason(seriesId: seriesId, seasonNumber: seasonNumber)
        if let error = viewModel.error, !error.isEmpty {
            InAppNotificationCenter.shared.showError(title: "Search Failed", message: error)
        } else {
            let label = seasonNumber == 0 ? "Specials" : "Season \(seasonNumber)"
            InAppNotificationCenter.shared.showSuccess(
                title: "Search Queued",
                message: "\(label) (\(episodeCount) \(episodeCount == 1 ? "episode" : "episodes")) – search sent to indexers."
            )
        }
    }

    // MARK: - Helpers

    private var episodeFileDeleteBinding: Binding<Bool> {
        Binding(
            get: { selectedEpisodeFileForDeletion != nil },
            set: { isPresented in
                if !isPresented {
                    selectedEpisodeFileForDeletion = nil
                }
            }
        )
    }

    private var episodeFilesCard: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    isFilesExpanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Files")
                            .font(.subheadline.weight(.semibold))
                        Text("\(episodeFiles.count) episode files")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isFilesExpanded ? 90 : 0))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isFilesExpanded {
                Divider()
                ForEach(Array(episodeFiles.enumerated()), id: \.element.id) { index, file in
                    let bEp = bazarrEpisode(for: file)
                    ArrMediaFileRow(config: file.arrMediaFileConfig(
                        showSeasonBadge: true,
                        subtitles: bEp?.subtitles.isEmpty == false ? bEp?.subtitles : nil,
                        onDelete: { selectedEpisodeFileForDeletion = file }
                    ))
                    if index < episodeFiles.count - 1 {
                        Divider().padding(.leading, 42)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func sectionLabel(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.headline)
            .foregroundStyle(.white)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // The window's single toolbar carries the list column's actions and this
        // screen's, and both arrive as `.primaryAction`, so this menu landed against
        // the leading edge of the detail column - a second "…" a few points from the
        // list's own, with nothing to say which acted on what. The spacer pushes this
        // one to the window's trailing edge, clear of the list's group.
        #if os(macOS)
        ToolbarSpacer(.flexible, placement: .primaryAction)
        #endif
        ToolbarItem(placement: .primaryAction) {
            if isInLibrary {
                Menu {
                    if let series = actionCopy {
                        // Each of these edits one server's copy. With a pair they
                        // nest a server choice rather than inheriting a mode set
                        // further down a page the toolbar cannot see.
                        serverScopedMenuItem(title: "Edit", systemImage: "slider.horizontal.3") { _ in
                            showEditSheet = true
                        }

                        serverScopedMenuItem(title: "Change Root Folder", systemImage: "folder") { copy in
                            rootFolderText = copy.rootFolderPath ?? ""
                            showRootFolderAlert = true
                        }

                        serverScopedMenuItem(
                            title: series.monitored == true ? "Unmonitor" : "Monitor",
                            systemImage: series.monitored == true ? "bookmark.slash" : "bookmark.fill",
                            choiceLabel: { ref, copy in
                                "\(ref.shortLabel) - \(copy.monitored == true ? "Unmonitor" : "Monitor")"
                            }
                        ) { copy in
                            Task { await viewModel.toggleSeriesMonitored(copy) }
                        }

                        serverScopedMenuItem(
                            title: "Rename Files",
                            systemImage: "pencil.and.list.clipboard",
                            isEnabled: !isRenamingFiles
                        ) { _ in
                            showRenameFilesAlert = true
                        }

                        if series.path != nil {
                            serverScopedMenuItem(title: "Manual Import", systemImage: "tray.and.arrow.down.fill") { _ in
                                showManualImport = true
                            }
                        }

                        Divider()
                    }
                    Button {
                        Task { try? await viewModel.refreshSeries() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
                .alert("Rename All Episode Files?", isPresented: $showRenameFilesAlert) {
                    Button("Rename") { Task { await renameSeriesFiles() } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("All episode files for this series will be renamed on disk to match the current naming format configured in Sonarr.")
                }
            }
        }
    }
}

#if DEBUG
#Preview("Library") {
    SonarrPreviewHost { manager in
        let viewModel = SonarrViewModel.previewDetail(serviceManager: manager)
        NavigationStack {
            SonarrSeriesDetailView(seriesId: SonarrSeries.preview.id, viewModel: viewModel)
        }
    }
}

#Preview("Missing Metadata") {
    SonarrPreviewHost { manager in
        let viewModel = SonarrViewModel.previewDetail(.previewMissingArt, serviceManager: manager)
        NavigationStack {
            SonarrSeriesDetailView(seriesId: SonarrSeries.previewMissingArt.id, viewModel: viewModel)
        }
    }
}

#Preview("Discover") {
    SonarrPreviewHost { manager in
        let viewModel = SonarrViewModel(previewSeries: [], serviceManager: manager)
        NavigationStack {
            SonarrSeriesDetailView(series: .previewDiscover, viewModel: viewModel)
        }
    }
}

#Preview("Loading Episodes") {
    SonarrPreviewHost { manager in
        let series = SonarrSeries.preview
        let viewModel = SonarrViewModel(
            previewSeries: [series],
            episodes: [series.id: []],
            isLoadingEpisodes: true,
            serviceManager: manager
        )
        NavigationStack {
            SonarrSeriesDetailView(seriesId: series.id, viewModel: viewModel)
        }
    }
}

#Preview("Error") {
    SonarrPreviewHost { manager in
        let viewModel = SonarrViewModel.previewDetail(
            serviceManager: manager,
            error: "Sonarr returned 500 Internal Server Error."
        )
        NavigationStack {
            SonarrSeriesDetailView(seriesId: SonarrSeries.preview.id, viewModel: viewModel)
        }
    }
}

#Preview("Connection Issue") {
    SonarrPreviewHost(state: .sonarrConnectionError("Unable to reach Sonarr - check host and port.")) { manager in
        let viewModel = SonarrViewModel(
            previewSeries: [.preview],
            error: "Unable to reach Sonarr - check host and port.",
            serviceManager: manager
        )
        NavigationStack {
            SonarrSeriesDetailView(seriesId: SonarrSeries.preview.id, viewModel: viewModel)
        }
    }
}
#endif
