import SwiftUI

struct ArrWantedView: View {
    @Environment(ArrServiceManager.self) private var serviceManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hasDetailPane) private var hasDetailPane

    @State private var sonarrViewModel: SonarrViewModel?
    @State private var radarrViewModel: RadarrViewModel?
    @State private var bazarrViewModel: BazarrViewModel?
    @State private var scope: ArrWantedScope
    /// Missing or Cutoff Unmet. Bazarr has no cutoff, so Subtitles is only a
    /// scope of the Missing list.
    @State private var kind: ArrWantedKind = .missing

    @State private var showSearchAllConfirm = false
    @State private var isSearchingAll = false
    /// Which missing item the detail pane is showing, at regular width.
    @Environment(\.sidebarNavigationColumn) private var sidebarColumn
    @Environment(TrawlColumnSelection<ArrWantedDestination>.self) private var sharedSelection: TrawlColumnSelection<ArrWantedDestination>?
    @State private var localSelection = TrawlColumnSelection<ArrWantedDestination>()
    private var selectionStore: TrawlColumnSelection<ArrWantedDestination> {
        sidebarColumn == nil || showsCloseButton ? localSelection : (sharedSelection ?? localSelection)
    }
    private var selectedMedia: ArrWantedDestination? { selectionStore.selection }

    let showsCloseButton: Bool

    init(initialScope: ArrWantedScope = .all, showsCloseButton: Bool = false) {
        _scope = State(initialValue: initialScope)
        self.showsCloseButton = showsCloseButton
    }

    #if DEBUG
    init(
        previewSonarrWanted: [SonarrEpisode],
        previewRadarrWanted: [RadarrMovie],
        serviceManager: ArrServiceManager = .preview(.allConfigured),
        initialScope: ArrWantedScope = .all,
        showsCloseButton: Bool = false
    ) {
        let sonarrVM = SonarrViewModel(serviceManager: serviceManager)
        sonarrVM.setPreviewWantedRecords(previewSonarrWanted)

        let radarrVM = RadarrViewModel(serviceManager: serviceManager)
        radarrVM.setPreviewWantedRecords(previewRadarrWanted)

        _sonarrViewModel = State(initialValue: sonarrVM)
        _radarrViewModel = State(initialValue: radarrVM)
        _scope = State(initialValue: initialScope)
        self.showsCloseButton = showsCloseButton
    }
    #endif

    private var hasConfiguredService: Bool {
        serviceManager.hasSonarrInstance || serviceManager.hasRadarrInstance || serviceManager.hasBazarrInstance
    }

    private var hasArrService: Bool {
        serviceManager.hasSonarrInstance || serviceManager.hasRadarrInstance
    }

    /// Subtitles has no cutoff, so it is not a scope of the Cutoff Unmet list.
    private var scopes: [ArrWantedScope] {
        kind == .missing ? ArrWantedScope.allCases : ArrWantedScope.allCases.filter { $0 != .subtitles }
    }

    private var wantedServices: [ArrServiceType] {
        var services: [ArrServiceType] = []
        if serviceManager.hasSonarrInstance { services.append(.sonarr) }
        if serviceManager.hasRadarrInstance { services.append(.radarr) }
        if serviceManager.hasBazarrInstance { services.append(.bazarr) }
        return services
    }

    private var hasConnectedService: Bool {
        serviceManager.hasAnyConnectedSonarrInstance || serviceManager.hasAnyConnectedRadarrInstance || serviceManager.hasAnyConnectedBazarrInstance
    }

    private var showsSubtitles: Bool { kind == .missing && scope.includesSubtitles }

    private var isLoading: Bool {
        sonarrViewModel?.isLoadingWanted == true ||
        radarrViewModel?.isLoadingWanted == true ||
        (showsSubtitles && (bazarrViewModel?.isLoadingSeries == true || bazarrViewModel?.isLoadingMovies == true))
    }

    private var hasError: Bool {
        (sonarrViewModel?.error?.isEmpty == false) ||
        (radarrViewModel?.error?.isEmpty == false) ||
        (showsSubtitles && (bazarrViewModel?.seriesError?.isEmpty == false || bazarrViewModel?.moviesError?.isEmpty == false))
    }

    private var errorDescription: String {
        var errors: [String] = []
        if let sonarrError = sonarrViewModel?.error, !sonarrError.isEmpty {
            errors.append("Sonarr: \(sonarrError)")
        }
        if let radarrError = radarrViewModel?.error, !radarrError.isEmpty {
            errors.append("Radarr: \(radarrError)")
        }
        if showsSubtitles, let seriesError = bazarrViewModel?.seriesError, !seriesError.isEmpty {
            errors.append("Bazarr series: \(seriesError)")
        }
        if showsSubtitles, let moviesError = bazarrViewModel?.moviesError, !moviesError.isEmpty {
            errors.append("Bazarr movies: \(moviesError)")
        }
        return errors.isEmpty ? "An error occurred loading \(kind == .missing ? "missing items" : "items below their cutoff")." : errors.joined(separator: "\n")
    }

    private var canSearchAllMissing: Bool {
        switch scope {
        case .all:
            return sonarrViewModel?.isConnected == true ||
                radarrViewModel?.isConnected == true ||
                (kind == .missing && bazarrViewModel?.isConnected == true)
        case .series:
            return sonarrViewModel?.isConnected == true
        case .movies:
            return radarrViewModel?.isConnected == true
        case .subtitles:
            return kind == .missing && bazarrViewModel?.isConnected == true
        }
    }

    private var searchAllTitle: String {
        kind == .missing ? "Search All Missing" : "Search All Cutoff Unmet"
    }

    private var searchAllConfirmMessage: String {
        if kind == .cutoffUnmet {
            switch scope {
            case .series:
                return "Sonarr will search for better releases of every episode below its quality cutoff."
            case .movies:
                return "Radarr will search for better releases of every movie below its quality cutoff."
            case .all, .subtitles:
                return "Sonarr and Radarr will search for better releases of everything below its quality cutoff."
            }
        }
        switch scope {
        case .all:
            return "This will trigger a search for all missing items across your connected Arr services."
        case .series:
            return "This will trigger a search for all missing series items."
        case .movies:
            return "This will trigger a search for all missing movies."
        case .subtitles:
            return "This will trigger a Bazarr search for all missing subtitles."
        }
    }

    /// The missing list beside whatever it has open.
    ///
    /// Not while it is a sheet: presented from the Series and Movies toolbars this is
    /// a panel a few hundred points wide, with no room for a pane beside the list.
    @ViewBuilder
    private var wantedPanes: some View {
        if showsCloseButton {
            wantedScreen
                .navigationTitle(kind.title)
        } else {
            TrawlListDetailPanes(title: kind.title) {
                wantedScreen
            } detail: {
                selectedMediaDetail
            }
        }
    }

    private func selectionAction(for destination: ArrWantedDestination?) -> (() -> Void)? {
        guard hasDetailPane, !showsCloseButton, let destination else { return nil }
        return { selectionStore.selection = destination }
    }

    /// Nothing selected to begin with - this is a list of things that are *absent*,
    /// and opening one of them by default says nothing about which one matters.
    @ViewBuilder
    private var selectedMediaDetail: some View {
        if let selectedMedia {
            Group {
                switch selectedMedia {
                case .media(let destination):
                    ArrMediaDetailPane(destination: destination)
                case .bazarrSeries(let id):
                    BazarrSeriesDetailView(seriesId: id, viewModel: BazarrViewModel(serviceManager: serviceManager))
                case .bazarrMovie(let id):
                    BazarrMovieDetailView(radarrId: id, viewModel: BazarrViewModel(serviceManager: serviceManager))
                }
            }
            .id(selectedMedia)
        } else {
            listDetailPlaceholder(kind == .missing ? "Select a missing item to view it" : "Select an item to view it", systemImage: "exclamationmark.magnifyingglass")
        }
    }

    private var wantedScreen: some View {
        Group {
            if !hasConfiguredService {
                ServiceSetupView(title: "No Services Configured", message: "Connect Sonarr, Radarr, or Bazarr to view monitored items with missing files or subtitles.", systemImage: "server.rack")
                .scrollableUnavailableState()
            } else if !hasConnectedService {
                ArrServicesConnectionStatusView(
                    services: wantedServices,
                    title: "Services Unreachable",
                    message: "Unable to reach your configured Sonarr, Radarr, or Bazarr servers."
                )
            } else {
                ArrLoadingErrorEmptyView(
                    isLoading: isLoading,
                    error: hasError ? errorDescription : nil,
                    isEmpty: isEmpty,
                    emptyTitle: kind == .missing ? "Nothing Missing" : "Nothing Below Cutoff",
                    emptyIcon: "checkmark.circle",
                    emptyDescription: kind == .missing
                        ? "There are no monitored files or subtitles missing right now."
                        : "Every monitored file meets its quality profile's cutoff.",
                    onRetry: nil
                ) {
                    List {
                        if scope.includesSeries, let sonarrViewModel, !sonarrViewModel.wantedEpisodes.isEmpty {
                            Section("Series") {
                                ForEach(sonarrViewModel.wantedEpisodes) { episode in
                                    WantedEpisodeRow(
                                        episode: episode,
                                        instance: badgeInstance(episode.instanceID, .sonarr),
                                        isSelected: selectedMedia != nil && selectedMedia == episode.seriesId.map { .media(.series(id: $0, instanceID: episode.instanceID)) },
                                        onSelect: selectionAction(for: episode.seriesId.map { .media(.series(id: $0, instanceID: episode.instanceID)) })
                                    ) {
                                        await searchEpisode(episode, in: sonarrViewModel)
                                    }
                                }

                                if sonarrViewModel.canLoadMoreWanted {
                                    Button {
                                        Task { await sonarrViewModel.loadMoreWanted() }
                                    } label: {
                                        loadMoreLabel(isLoading: sonarrViewModel.isLoadingWanted)
                                    }
                                }
                            }
                        }

                        if scope.includesMovies, let radarrViewModel, !radarrViewModel.wantedMovies.isEmpty {
                            Section("Movies") {
                                ForEach(radarrViewModel.wantedMovies) { movie in
                                    WantedMovieRow(
                                        movie: movie,
                                        instance: badgeInstance(movie.instanceID, .radarr),
                                        isSelected: selectedMedia == .media(.movie(id: movie.id, instanceID: movie.instanceID)),
                                        onSelect: selectionAction(for: .media(.movie(id: movie.id, instanceID: movie.instanceID)))
                                    ) {
                                        await searchMovie(movie, in: radarrViewModel)
                                    }
                                }

                                if radarrViewModel.canLoadMoreWanted {
                                    Button {
                                        Task { await radarrViewModel.loadMoreWanted() }
                                    } label: {
                                        loadMoreLabel(isLoading: radarrViewModel.isLoadingWanted)
                                    }
                                }
                            }
                        }

                        if showsSubtitles, let bazarrViewModel {
                            let missingSeries = bazarrViewModel.filteredSeries.filter { $0.episodeMissingCount > 0 }
                            let missingMovies = bazarrViewModel.filteredMovies.filter { !$0.missingSubtitles.isEmpty }

                            if !missingSeries.isEmpty {
                                Section("Missing Subtitles — Series") {
                                    ForEach(missingSeries) { series in
                                        BazarrWantedSeriesRow(series: series, isSelected: selectedMedia == .bazarrSeries(series.sonarrSeriesId), onSelect: selectionAction(for: .bazarrSeries(series.sonarrSeriesId))) {
                                            await searchBazarrSeries(series, in: bazarrViewModel)
                                        }
                                    }
                                }
                            }

                            if !missingMovies.isEmpty {
                                Section("Missing Subtitles — Movies") {
                                    ForEach(missingMovies) { movie in
                                        BazarrWantedMovieRow(movie: movie, isSelected: selectedMedia == .bazarrMovie(movie.radarrId), onSelect: selectionAction(for: .bazarrMovie(movie.radarrId))) {
                                            await searchBazarrMovie(movie, in: bazarrViewModel)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
        }
        .safeAreaInset(edge: .top) {
            if hasConfiguredService {
                VStack(spacing: 8) {
                    if hasArrService {
                        Picker("List", selection: Binding(
                            get: { kind },
                            set: { newKind in Task { await showKind(newKind) } }
                        )) {
                            ForEach(ArrWantedKind.allCases, id: \.self) { kind in
                                Text(kind.title).tag(kind)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .padding(.horizontal, 15)
                    }
                    TrawlSegmentBar("Scope", selection: Binding(
                        get: { scope },
                        set: { newScope in withAnimation { scope = newScope } }
                    ), items: scopes.map(\.segmentBarItem))
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    var body: some View {
        if sidebarColumn == .detail && !showsCloseButton {
            selectedMediaDetail
                .environment(\.isDetailPane, true)
                .environment(\.sidebarNavigationColumn, nil)
                .arrMediaNavigationDestinations()
        } else {
            listBody
        }
    }

    private var listBody: some View {
        wantedPanes
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .background(backgroundGradient)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: platformCancellationPlacement) {
                    #if os(macOS)
                    Button("Close") { dismiss() }
                    #else
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close")
                    #endif
                }
            }
            if hasConfiguredService {
                #if os(macOS)
                ToolbarItem(placement: showsCloseButton ? .confirmationAction : platformTopBarTrailingPlacement) {
                    searchAllMissingToolbarContent
                }
                #else
                if !showsCloseButton {
                    ToolbarItem(placement: platformTopBarTrailingPlacement) {
                        searchAllMissingToolbarContent
                    }
                }
                #endif
            }
        }
        #if os(iOS)
        .prominentSearchAllMissing(
            searchAllTitle,
            isPresented: showsCloseButton && hasConfiguredService,
            isLoading: isSearchingAll,
            isDisabled: !canSearchAllMissing
        ) {
            showSearchAllConfirm = true
        }
        #endif
        .alert("\(searchAllTitle)?", isPresented: $showSearchAllConfirm) {
            Button("Search") {
                Task { await searchAllMissing() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(searchAllConfirmMessage)
        }
        .task(id: reloadKey) {
            #if DEBUG
            if ArrPreviewRuntime.isActive { return }
            #endif
            await initializeIfNeeded()
            await reloadWanted()
        }
        .refreshable {
            await reloadWanted()
        }
        .arrMediaNavigationDestinations()
    }

    @ViewBuilder
    private var searchAllMissingToolbarContent: some View {
        if isSearchingAll {
            ProgressView()
        } else {
            // An icon, not the words: a text button this wide pushed the inline
            // title to the leading edge, the only pushed screen besides Backups
            // that did. The label still carries the full name for VoiceOver.
            Button {
                showSearchAllConfirm = true
            } label: {
                Label(searchAllTitle, systemImage: "sparkle.magnifyingglass")
            }
            .disabled(!canSearchAllMissing)
        }
    }

    // MARK: - Computed

    private var isEmpty: Bool {
        let sonarrIsEmpty = sonarrViewModel?.wantedEpisodes.isEmpty ?? true
        let radarrIsEmpty = radarrViewModel?.wantedMovies.isEmpty ?? true
        let bazarrSeriesIsEmpty = bazarrViewModel?.filteredSeries.filter { $0.episodeMissingCount > 0 }.isEmpty ?? true
        let bazarrMoviesIsEmpty = bazarrViewModel?.filteredMovies.filter { !$0.missingSubtitles.isEmpty }.isEmpty ?? true
        let bazarrIsEmpty = kind == .cutoffUnmet || (bazarrSeriesIsEmpty && bazarrMoviesIsEmpty)

        switch scope {
        case .all:    return sonarrIsEmpty && radarrIsEmpty && bazarrIsEmpty
        case .series: return sonarrIsEmpty
        case .movies: return radarrIsEmpty
        case .subtitles: return bazarrIsEmpty
        }
    }

    private var reloadKey: String {
        // Active Sonarr/Radarr instance IDs are part of the key so switching between
        // connected instances reloads wanted items for the now-active instance.
        "\(serviceManager.arrConnectionKey)-\(serviceManager.hasAnyConnectedBazarrInstance)-\(serviceManager.activeBazarrProfileID?.uuidString ?? "none")"
    }

    // MARK: - Actions

    /// The server a wanted row belongs to, shown only when a second instance of
    /// that service exists. Missing in HD and missing in 4K are separate rows
    /// with separate searches, so the badge is what distinguishes them.
    private func badgeInstance(_ instanceID: UUID?, _ serviceType: ArrServiceType) -> ArrInstanceRef? {
        guard serviceManager.showsInstanceProvenance(for: serviceType) else { return nil }
        return serviceManager.instanceRef(serviceType, id: instanceID)
    }

    private func searchEpisode(_ episode: SonarrEpisode, in vm: SonarrViewModel) async {
        await vm.searchEpisode(episode)
        if vm.error == nil {
            InAppNotificationCenter.shared.showSuccess(
                title: "Search Queued",
                message: searchQueuedMessage(episode.episodeIdentifier, instanceID: episode.instanceID, serviceType: .sonarr)
            )
        }
    }

    private func searchMovie(_ movie: RadarrMovie, in vm: RadarrViewModel) async {
        // Routed to the server the row came from: a movie missing on the 4K
        // server must be searched there, not on whichever Radarr is active.
        let didStart = await vm.searchMovie(movieId: movie.id, instanceID: movie.instanceID)
        if didStart {
            InAppNotificationCenter.shared.showSuccess(
                title: "Search Queued",
                message: searchQueuedMessage(movie.title, instanceID: movie.instanceID, serviceType: .radarr)
            )
        }
    }

    private func searchQueuedMessage(_ subject: String, instanceID: UUID?, serviceType: ArrServiceType) -> String {
        guard let ref = badgeInstance(instanceID, serviceType) else {
            return "\(subject) was sent to \(serviceType.displayName) for automatic search."
        }
        return "\(subject) was sent to \(ref.displayName) for automatic search."
    }

    private func searchBazarrSeries(_ series: BazarrSeries, in vm: BazarrViewModel) async {
        do {
            try await vm.runSeriesAction(.searchMissing, seriesId: series.sonarrSeriesId)
            InAppNotificationCenter.shared.showSuccess(title: "Subtitle Search Started", message: "\(series.title) was sent to Bazarr.")
        } catch {
            InAppNotificationCenter.shared.showError(title: "Subtitle Search Failed", message: error.localizedDescription)
        }
    }

    private func searchBazarrMovie(_ movie: BazarrMovie, in vm: BazarrViewModel) async {
        do {
            try await vm.runMovieAction(.searchMissing, radarrId: movie.radarrId)
            InAppNotificationCenter.shared.showSuccess(title: "Subtitle Search Started", message: "\(movie.title) was sent to Bazarr.")
        } catch {
            InAppNotificationCenter.shared.showError(title: "Subtitle Search Failed", message: error.localizedDescription)
        }
    }

    private func searchAllMissing() async {
        guard !isSearchingAll else { return }
        isSearchingAll = true
        defer { isSearchingAll = false }
        var errors: [String] = []
        let sonarrCanSearch = sonarrViewModel?.isConnected == true
        let radarrCanSearch = radarrViewModel?.isConnected == true
        let bazarrCanSearch = bazarrViewModel?.isConnected == true

        await withTaskGroup(of: String?.self) { group in
            let kind = kind
            if scope.includesSeries, let sonarrViewModel, sonarrCanSearch {
                group.addTask {
                    do {
                        if kind == .cutoffUnmet {
                            try await sonarrViewModel.searchAllCutoffUnmet(noun: "episodes")
                            return nil
                        }
                        try await sonarrViewModel.searchAllMissing(noun: "series")
                        return nil
                    } catch {
                        return "Sonarr: \(error.localizedDescription)"
                    }
                }
            }
            if scope.includesMovies, let radarrViewModel, radarrCanSearch {
                group.addTask {
                    do {
                        if kind == .cutoffUnmet {
                            try await radarrViewModel.searchAllCutoffUnmet(noun: "movies")
                            return nil
                        }
                        try await radarrViewModel.searchAllMissing(noun: "movies")
                        return nil
                    } catch {
                        return "Radarr: \(error.localizedDescription)"
                    }
                }
            }
            if kind == .missing, scope.includesSubtitles, let bazarrViewModel, bazarrCanSearch {
                let missingSeries = bazarrViewModel.filteredSeries.filter { $0.episodeMissingCount > 0 }
                let missingMovies = bazarrViewModel.filteredMovies.filter { !$0.missingSubtitles.isEmpty }
                group.addTask {
                    for series in missingSeries {
                        do {
                            try await bazarrViewModel.runSeriesAction(.searchMissing, seriesId: series.sonarrSeriesId)
                        } catch {
                            return "Bazarr \(series.title): \(error.localizedDescription)"
                        }
                    }
                    for movie in missingMovies {
                        do {
                            try await bazarrViewModel.runMovieAction(.searchMissing, radarrId: movie.radarrId)
                        } catch {
                            return "Bazarr \(movie.title): \(error.localizedDescription)"
                        }
                    }
                    return nil
                }
            }

            for await result in group {
                if Task.isCancelled { break }
                if let result {
                    errors.append(result)
                }
            }
        }

        if errors.isEmpty {
            InAppNotificationCenter.shared.showSuccess(
                title: "Search Queued",
                message: successMessageForAllMissingSearch
            )
        } else {
            InAppNotificationCenter.shared.showError(
                title: "Search Failed",
                message: errors.joined(separator: "\n")
            )
        }
    }

    // MARK: - Data

    private func initializeIfNeeded() async {
        if serviceManager.hasAnyConnectedSonarrInstance, sonarrViewModel == nil {
            sonarrViewModel = SonarrViewModel(serviceManager: serviceManager)
        }
        if serviceManager.hasAnyConnectedRadarrInstance, radarrViewModel == nil {
            radarrViewModel = RadarrViewModel(serviceManager: serviceManager)
        }
        if serviceManager.hasAnyConnectedBazarrInstance, bazarrViewModel == nil {
            bazarrViewModel = BazarrViewModel(serviceManager: serviceManager)
        }
        // Keep ViewModels alive to preserve pagination state
        // Connection state is checked via VM's isConnected property
    }

    /// Switches list. Subtitles has no Cutoff Unmet list, so that scope falls
    /// back to All rather than showing an empty screen.
    private func showKind(_ newKind: ArrWantedKind) async {
        guard newKind != kind else { return }
        withAnimation {
            kind = newKind
            if newKind == .cutoffUnmet, scope == .subtitles { scope = .all }
        }
        selectionStore.selection = nil
        await withTaskGroup(of: Void.self) { group in
            if let sonarrViewModel, sonarrViewModel.isConnected {
                group.addTask { await sonarrViewModel.showWanted(newKind) }
            }
            if let radarrViewModel, radarrViewModel.isConnected {
                group.addTask { await radarrViewModel.showWanted(newKind) }
            }
        }
    }

    private func reloadWanted() async {
        await withTaskGroup(of: Void.self) { group in
            if let sonarrViewModel, sonarrViewModel.isConnected {
                group.addTask { await sonarrViewModel.loadWanted() }
            }
            if let radarrViewModel, radarrViewModel.isConnected {
                group.addTask { await radarrViewModel.loadWanted() }
            }
            if let bazarrViewModel, bazarrViewModel.isConnected {
                group.addTask {
                    await bazarrViewModel.loadSeries()
                    await bazarrViewModel.loadMovies()
                }
            }
        }
    }

    private var successMessageForAllMissingSearch: String {
        if kind == .cutoffUnmet {
            switch scope {
            case .series: return "Upgrade searches sent for episodes below their cutoff."
            case .movies: return "Upgrade searches sent for movies below their cutoff."
            case .all, .subtitles: return "Upgrade searches sent for everything below its cutoff."
            }
        }
        switch scope {
        case .all:
            return "Searches sent for all missing series and movies."
        case .series:
            return "Searches sent for all missing series."
        case .movies:
            return "Searches sent for all missing movies."
        case .subtitles:
            return "Searches sent for missing subtitles."
        }
    }

    private var backgroundGradient: some View {
        ZStack {
            #if os(macOS)
            Color(nsColor: .windowBackgroundColor)
            #else
            Color(uiColor: .systemGroupedBackground)
            #endif
            LinearGradient(
                colors: [Color.orange.opacity(0.15), Color.clear],
                startPoint: .top,
                endPoint: .center
            )
            RadialGradient(
                colors: [Color.orange.opacity(0.12), Color.clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 240
            )
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func loadMoreLabel(isLoading: Bool) -> some View {
        HStack {
            Spacer()
            if isLoading {
                ProgressView().controlSize(.small)
            } else {
                Text("Load More")
            }
            Spacer()
        }
    }
}


// MARK: - Scope

enum ArrWantedScope: CaseIterable, Hashable {
    case all
    case series
    case movies
    case subtitles

    var title: String {
        switch self {
        case .all:    "All"
        case .series: "Series"
        case .movies: "Movies"
        case .subtitles: "Subtitles"
        }
    }

    var segmentBarItem: TrawlSegmentBarItem<Self> {
        TrawlSegmentBarItem(title, value: self)
    }

    var includesSeries: Bool {
        self == .all || self == .series
    }

    var includesMovies: Bool {
        self == .all || self == .movies
    }

    var includesSubtitles: Bool {
        self == .all || self == .subtitles
    }
}

// MARK: - Row views

private struct WantedEpisodeRow: View {
    let episode: SonarrEpisode
    var instance: ArrInstanceRef? = nil
    var isSelected = false
    var onSelect: (() -> Void)?
    let onSearch: @MainActor () async -> Void

    var body: some View {
        WantedItemActionRow(title: episode.series?.title ?? "Unknown Series", isSelected: isSelected, onSelect: onSelect, onSearch: onSearch) {
            rowContent
        }
    }

    private var rowContent: some View {
        HStack(spacing: 12) {
            ArrArtworkView(url: episode.series?.posterURL) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    Image(systemName: "tv")
                        .font(.system(size: 14))
                        .foregroundStyle(.purple)
                }
            }
            .frame(width: 46, height: 69)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(episode.series?.title ?? "Unknown Series")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let instance {
                        ArrInstanceBadge(label: instance.shortLabel, ordinal: instance.ordinal)
                    }
                }

                if let title = episode.title, !title.isEmpty {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    wantedStatusChip(episode.episodeIdentifier, color: ServiceIdentity.sonarr.brandColor)
                    wantedStatusChip(formatDate(episode.airDate), color: .secondary)
                }
            }

            Spacer()
        }
        .contentShape(Rectangle())
    }

    private func formatDate(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "TBA" }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: value) else { return value }
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }
}

private struct WantedMovieRow: View {
    let movie: RadarrMovie
    var instance: ArrInstanceRef? = nil
    var isSelected = false
    var onSelect: (() -> Void)?
    let onSearch: @MainActor () async -> Void

    var body: some View {
        WantedItemActionRow(title: movie.title, isSelected: isSelected, onSelect: onSelect, onSearch: onSearch) {
            rowContent
        }
    }

    private var rowContent: some View {
        HStack(spacing: 12) {
            ArrArtworkView(url: movie.posterURL) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    Image(systemName: "film")
                        .font(.system(size: 14))
                        .foregroundStyle(.orange)
                }
            }
            .frame(width: 46, height: 69)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(movie.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let instance {
                        ArrInstanceBadge(label: instance.shortLabel, ordinal: instance.ordinal)
                    }
                }

                if let subtitle = movie.originalTitle,
                   subtitle != movie.title {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    if let year = movie.year {
                        wantedStatusChip(String(year), color: .secondary)
                    }
                    // Every row of the Missing list is missing; its release stage is
                    // the part worth reading.
                    wantedStatusChip(
                        movie.hasFile == true ? movie.displayStatus : movie.releaseStatusLabel,
                        color: ServiceIdentity.radarr.brandColor
                    )
                }
            }

            Spacer()
        }
        .contentShape(Rectangle())
    }
}

private struct BazarrWantedSeriesRow: View {
    let series: BazarrSeries
    var isSelected = false
    var onSelect: (() -> Void)?
    let onSearch: @MainActor () async -> Void

    var body: some View {
        WantedItemActionRow(title: series.title, isSelected: isSelected, onSelect: onSelect, onSearch: onSearch) {
            HStack(spacing: 12) {
                ArrArtworkView(url: series.poster.flatMap(URL.init(string:))) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                        Image(systemName: "captions.bubble")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 46, height: 69)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 3) {
                    Text(series.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Image(systemName: "captions.bubble.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        wantedStatusChip("\(series.episodeFileCount) files", color: .secondary)
                    }
                }

                Spacer()
            }
            .contentShape(Rectangle())
        }
    }
}

private struct BazarrWantedMovieRow: View {
    let movie: BazarrMovie
    var isSelected = false
    var onSelect: (() -> Void)?
    let onSearch: @MainActor () async -> Void

    var body: some View {
        WantedItemActionRow(title: movie.title, isSelected: isSelected, onSelect: onSelect, onSearch: onSearch) {
            HStack(spacing: 12) {
                ArrArtworkView(url: movie.poster.flatMap(URL.init(string:))) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                        Image(systemName: "captions.bubble")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 46, height: 69)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 3) {
                    Text(movie.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Image(systemName: "captions.bubble.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let year = movie.year {
                            wantedStatusChip(year, color: .secondary)
                        }
                    }
                }

                Spacer()
            }
            .contentShape(Rectangle())
        }
    }
}

private func wantedStatusChip(_ text: String, color: Color) -> some View {
    Text(text)
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
}

#if os(iOS)
private extension View {
    @ViewBuilder
    func prominentSearchAllMissing(
        _ title: String,
        isPresented: Bool,
        isLoading: Bool,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        if isPresented {
            prominentBottomButton(
                LocalizedStringKey(title),
                isLoading: isLoading,
                isDisabled: isDisabled,
                action: action
            )
        } else {
            self
        }
    }
}
#endif

#if DEBUG
#Preview("Missing - Loaded") {
    let manager = ArrServiceManager.preview(.allConfigured)
    PreviewHost(profiles: .allServices, arr: manager) {
        NavigationStack {
            ArrWantedView(
                previewSonarrWanted: SonarrEpisode.previewList,
                previewRadarrWanted: RadarrMovie.previewList.filter { $0.hasFile != true },
                serviceManager: manager
            )
        }
    }
}

#Preview("Missing - Empty") {
    let manager = ArrServiceManager.preview(.allConfigured)
    PreviewHost(profiles: .allServices, arr: manager) {
        NavigationStack {
            ArrWantedView(
                previewSonarrWanted: [],
                previewRadarrWanted: [],
                serviceManager: manager
            )
        }
    }
}

#Preview("Missing - Connection Issue") {
    PreviewHost(profiles: .arrOnly, arr: .preview(.sonarrConnectionError("Sonarr refused the API key."))) {
        NavigationStack {
            ArrWantedView(initialScope: .series)
        }
    }
}
#endif
