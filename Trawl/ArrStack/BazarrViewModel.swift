import Foundation
import Observation
import SwiftUI

enum BazarrSubtitleStatus {
    case allPresent
    case partial
    case none
    case unknown
}

/// Unified subtitle coverage that works whether or not Bazarr is configured.
///
/// Bazarr is authoritative when it has a language profile assigned to the item
/// (only then does it track wanted-vs-missing). Otherwise we fall back to the
/// embedded subtitle tracks reported by Radarr/Sonarr media info. Note the
/// fallback only sees *embedded* tracks - external `.srt` sidecars are invisible
/// to the Arr apps and only show up once Bazarr is managing the item.
enum SubtitleCoverage: Equatable, Sendable {
    case unknown                 // no file, or no information available
    case noneFound               // file present, no subtitles detected
    case presentUntracked        // subtitles present, not managed by a Bazarr profile
    case tracked(missing: Int)   // Bazarr profile active; missing == 0 means complete

    /// Splits an Arr `mediaInfo.subtitles` string (e.g. "English / Spanish") into languages.
    static func embeddedLanguages(from raw: String?) -> [String] {
        guard let raw else { return [] }
        return raw
            .split(whereSeparator: { $0 == "/" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static func coverage(bazarrMovie: BazarrMovie?, embeddedSubtitles: String?, hasFile: Bool) -> SubtitleCoverage {
        if let bazarrMovie, bazarrMovie.profileId != nil {
            return .tracked(missing: bazarrMovie.missingSubtitles.count)
        }
        let bazarrHasSubs = bazarrMovie.map { !$0.subtitles.isEmpty } ?? false
        let embeddedHasSubs = !embeddedLanguages(from: embeddedSubtitles).isEmpty
        if bazarrHasSubs || embeddedHasSubs { return .presentUntracked }
        return hasFile ? .noneFound : .unknown
    }

    /// `embeddedSubtitleFileCount` / `episodeFileCount` come from Sonarr episode files
    /// and are only known where they've been loaded (e.g. the series detail view).
    static func coverage(bazarrSeries: BazarrSeries?, embeddedSubtitleFileCount: Int?, episodeFileCount: Int?) -> SubtitleCoverage {
        if let bazarrSeries, bazarrSeries.profileId != nil {
            if bazarrSeries.episodeFileCount == 0 { return .unknown }
            return .tracked(missing: bazarrSeries.episodeMissingCount)
        }
        guard let embeddedSubtitleFileCount else { return .unknown }
        if embeddedSubtitleFileCount > 0 { return .presentUntracked }
        if let episodeFileCount, episodeFileCount > 0 { return .noneFound }
        return .unknown
    }

    /// Whether to show a subtitle indicator at all (hidden when we know nothing).
    var hasIndicator: Bool { self != .unknown }

    /// True when the item is fully covered (complete via Bazarr, or present without tracking).
    var isFullyCovered: Bool {
        switch self {
        case .tracked(let missing): return missing == 0
        case .presentUntracked: return true
        case .noneFound, .unknown: return false
        }
    }

    /// Tint for the compact captions icon used in list rows.
    var iconTint: Color {
        switch self {
        case .tracked(let missing): return missing == 0 ? .teal : .orange
        case .presentUntracked: return .teal
        case .noneFound, .unknown: return .secondary
        }
    }

    var badgeLabel: String {
        switch self {
        case .unknown: return ""
        case .noneFound: return "No Subs"
        case .presentUntracked: return "Subs Present"
        // "1 Missing" sat next to "Monitored" in a show's header and read as a
        // missing episode. It counts subtitles.
        case .tracked(let missing):
            switch missing {
            case 0: return "Subs Complete"
            case 1: return "1 Sub Missing"
            default: return "\(missing) Subs Missing"
            }
        }
    }

    var badgeColor: Color {
        switch self {
        case .unknown, .noneFound: return .secondary
        case .presentUntracked: return .teal
        case .tracked(let missing): return missing == 0 ? .teal : .orange
        }
    }
}

@MainActor
@Observable
final class BazarrViewModel: ArrLibraryViewModel<BazarrSeries, BazarrAPIClient> {

    private(set) var series: [BazarrSeries] = []
    private(set) var movies: [BazarrMovie] = []
    private(set) var episodes: [Int: [BazarrEpisode]] = [:] // seriesId -> episodes
    private(set) var isLoadingSeries = false
    private(set) var isLoadingMovies = false
    private(set) var isLoadingEpisodes = false
    private(set) var seriesError: String?
    private(set) var moviesError: String?
    private(set) var episodesError: String?

    var searchText = "" {
        didSet { Task { @MainActor in await applyFilters() } }
    }
    var showMonitoredOnly = false {
        didSet { Task { @MainActor in await applyFilters() } }
    }
    var showMissingOnly = false {
        didSet { Task { @MainActor in await applyFilters() } }
    }
    var sortNewestFirst = true {
        didSet { Task { @MainActor in await applyFilters() } }
    }

    private(set) var filteredSeries: [BazarrSeries] = []
    private(set) var filteredMovies: [BazarrMovie] = []

    var selectedTab: BazarrBrowserTab = .series

    #if DEBUG
    private var previewIsConnected: Bool?
    private var previewIsConnecting: Bool?
    private var previewConnectionError: String?
    #endif

    init(serviceManager: ArrServiceManager) {
        super.init(
            serviceManager: serviceManager,
            client: serviceManager.activeBazarrEntry?.client,
            // Resolve the client on every access rather than snapshotting it here.
            // Without this a retained view model keeps issuing requests against the
            // client it was born with, so an in-place profile reconnect silently
            // keeps talking to the old host - the same stale-client bug already
            // fixed for Sonarr and Radarr, which both pass a provider.
            clientProvider: { [weak serviceManager] in serviceManager?.activeBazarrEntry?.client }
        )
    }

    var isConnected: Bool {
        #if DEBUG
        if let previewIsConnected {
            return previewIsConnected
        }
        #endif
        guard let entry = serviceManager.activeBazarrEntry, entry.client != nil else {
            return false
        }
        return entry.isConnected
    }

    var isConnecting: Bool {
        #if DEBUG
        if let previewIsConnecting {
            return previewIsConnecting
        }
        #endif
        return serviceManager.activeBazarrEntry?.isConnecting ?? false
    }

    var connectionError: String? {
        #if DEBUG
        if let previewConnectionError {
            return previewConnectionError
        }
        #endif
        return serviceManager.bazarrConnectionError
    }

    // MARK: - Subtitle Status

    static func subtitleStatus(for series: BazarrSeries) -> BazarrSubtitleStatus {
        // With no language profile assigned, Bazarr requests no languages, so
        // `episodeMissingCount` is always 0 - that means "not tracked", not "complete".
        if series.profileId == nil { return .unknown }
        if series.episodeFileCount == 0 { return .unknown }
        if series.episodeMissingCount == 0 { return .allPresent }
        if series.episodeMissingCount == series.episodeFileCount { return .none }
        return .partial
    }

    static func subtitleStatus(for movie: BazarrMovie) -> BazarrSubtitleStatus {
        // With no language profile assigned, `missingSubtitles` is always empty
        // because Bazarr isn't tracking any languages - not because subtitles exist.
        if movie.profileId == nil { return .unknown }
        if movie.missingSubtitles.isEmpty { return .allPresent }
        return movie.subtitles.isEmpty ? .none : .partial
    }

    static func subtitleStatus(for episode: BazarrEpisode) -> BazarrSubtitleStatus {
        if episode.missingSubtitles.isEmpty { return .allPresent }
        return episode.subtitles.isEmpty ? .none : .partial
    }

    // MARK: - Load Data

    func loadSeries() async {
        guard let client else {
            seriesError = "No connected Bazarr instance"
            series = []
            await applyFilters()
            return
        }
        isLoadingSeries = true
        seriesError = nil
        do {
            let page = try await client.getSeries(start: 0, length: -1)
            series = page.data
            setLibraryItems(page.data)
            await applyFilters()
        } catch {
            seriesError = error.localizedDescription
            series = []
            setLibraryItems([])
            await applyFilters()
        }
        isLoadingSeries = false
    }

    func loadMovies() async {
        guard let client else {
            moviesError = "No connected Bazarr instance"
            movies = []
            await applyFilters()
            return
        }
        isLoadingMovies = true
        moviesError = nil
        do {
            let page = try await client.getMovies(start: 0, length: -1)
            movies = page.data
            await applyFilters()
        } catch {
            moviesError = error.localizedDescription
            movies = []
            await applyFilters()
        }
        isLoadingMovies = false
    }

    func loadEpisodes(for seriesId: Int) async {
        guard let client else {
            episodesError = "No connected Bazarr instance"
            episodes[seriesId] = []
            return
        }
        isLoadingEpisodes = true
        episodesError = nil
        do {
            let eps = try await client.getEpisodes(seriesIds: [seriesId])
            episodes[seriesId] = eps
        } catch {
            episodesError = error.localizedDescription
            episodes[seriesId] = []
        }
        isLoadingEpisodes = false
    }

    // MARK: - Actions

    func runSeriesAction(_ action: BazarrSeriesAction, seriesId: Int) async throws {
        guard let client else { throw ArrError.noServiceConfigured }
        try await client.runSeriesAction(seriesId: seriesId, action: action)
    }

    func runMovieAction(_ action: BazarrSeriesAction, radarrId: Int) async throws {
        guard let client else { throw ArrError.noServiceConfigured }
        try await client.runMovieAction(radarrId: radarrId, action: action)
    }

    func setSeriesProfile(seriesId: Int, profileId: Int?) async throws {
        guard let client else { throw ArrError.noServiceConfigured }
        try await client.updateSeriesProfile(seriesIds: [seriesId], profileIds: [profileId.map(String.init)])
    }

    func setMovieProfile(radarrId: Int, profileId: Int?) async throws {
        guard let client else { throw ArrError.noServiceConfigured }
        try await client.updateMovieProfile(radarrIds: [radarrId], profileIds: [profileId.map(String.init)])
    }

    func downloadEpisodeSubtitles(seriesId: Int, episodeId: Int, language: String, forced: Bool, hi: Bool) async throws {
        guard let client else { throw ArrError.noServiceConfigured }
        try await client.downloadEpisodeSubtitles(seriesId: seriesId, episodeId: episodeId, language: language, forced: forced, hi: hi)
    }

    func deleteEpisodeSubtitles(seriesId: Int, episodeId: Int, language: String, forced: Bool, hi: Bool, path: String) async throws {
        guard let client else { throw ArrError.noServiceConfigured }
        try await client.deleteEpisodeSubtitles(seriesId: seriesId, episodeId: episodeId, language: language, forced: forced, hi: hi, path: path)
    }

    func downloadMovieSubtitles(radarrId: Int, language: String, forced: Bool, hi: Bool) async throws {
        guard let client else { throw ArrError.noServiceConfigured }
        try await client.downloadMovieSubtitles(radarrId: radarrId, language: language, forced: forced, hi: hi)
    }

    func deleteMovieSubtitles(radarrId: Int, language: String, forced: Bool, hi: Bool, path: String) async throws {
        guard let client else { throw ArrError.noServiceConfigured }
        try await client.deleteMovieSubtitles(radarrId: radarrId, language: language, forced: forced, hi: hi, path: path)
    }

    func interactiveSearchEpisode(episodeId: Int, language: String, hi: Bool, forced: Bool) async throws -> [BazarrInteractiveSearchResult] {
        guard let client else { throw ArrError.noServiceConfigured }
        return try await client.interactiveSearchEpisode(episodeId: episodeId, language: language, hi: hi, forced: forced)
    }

    func downloadInteractiveEpisodeSubtitle(episodeId: Int, seriesId: Int, provider: String, subtitle: String, language: String, hi: Bool, forced: Bool) async throws {
        guard let client else { throw ArrError.noServiceConfigured }
        try await client.downloadInteractiveEpisodeSubtitle(episodeId: episodeId, seriesId: seriesId, provider: provider, subtitle: subtitle, language: language, hi: hi, forced: forced)
    }

    func interactiveSearchMovie(radarrId: Int, language: String, hi: Bool, forced: Bool) async throws -> [BazarrInteractiveSearchResult] {
        guard let client else { throw ArrError.noServiceConfigured }
        return try await client.interactiveSearchMovie(radarrId: radarrId, language: language, hi: hi, forced: forced)
    }

    func downloadInteractiveMovieSubtitle(radarrId: Int, provider: String, subtitle: String, language: String, hi: Bool, forced: Bool) async throws {
        guard let client else { throw ArrError.noServiceConfigured }
        try await client.downloadInteractiveMovieSubtitle(radarrId: radarrId, provider: provider, subtitle: subtitle, language: language, hi: hi, forced: forced)
    }

    // MARK: - Filtering

    private func applyFilters() async {
        let result: [BazarrSeries]
        if searchText.isEmpty && !showMonitoredOnly && !showMissingOnly {
            result = series
        } else {
            result = series.filter { s in
                if !searchText.isEmpty {
                    if !s.title.localizedCaseInsensitiveContains(searchText) { return false }
                }
                if showMonitoredOnly && !s.monitored { return false }
                if showMissingOnly && s.episodeMissingCount == 0 { return false }
                return true
            }
        }
        filteredSeries = sortNewestFirst ? result.reversed() : result

        let movieResult: [BazarrMovie]
        if searchText.isEmpty && !showMonitoredOnly && !showMissingOnly {
            movieResult = movies
        } else {
            movieResult = movies.filter { m in
                if !searchText.isEmpty {
                    if !m.title.localizedCaseInsensitiveContains(searchText) { return false }
                }
                if showMonitoredOnly && !m.monitored { return false }
                if showMissingOnly && m.missingSubtitles.isEmpty { return false }
                return true
            }
        }
        filteredMovies = sortNewestFirst ? movieResult.reversed() : movieResult
    }

    // MARK: - Helpers

    func statusColor(for status: BazarrSubtitleStatus) -> Color {
        switch status {
        case .allPresent: .green
        case .partial: .orange
        case .none: .red
        case .unknown: .gray
        }
    }

    func statusIcon(for status: BazarrSubtitleStatus) -> String {
        switch status {
        case .allPresent: "checkmark.circle.fill"
        case .partial: "exclamationmark.triangle.fill"
        case .none: "xmark.circle.fill"
        case .unknown: "questionmark.circle.fill"
        }
    }
}

enum BazarrBrowserTab: String, CaseIterable {
    case series = "Series"
    case movies = "Movies"
}

#if DEBUG
extension BazarrViewModel {
    enum PreviewState {
        case loaded
        case heavy
        case empty
        case loading
        case error(String)
    }

    convenience init(
        previewState: PreviewState,
        serviceManager: ArrServiceManager = .preview(.allConfigured)
    ) {
        switch previewState {
        case .loaded:
            self.init(previewSeries: BazarrSeries.previewList, previewMovies: BazarrMovie.previewList, serviceManager: serviceManager)
        case .heavy:
            self.init(previewSeries: BazarrSeries.previewHeavyList, previewMovies: BazarrMovie.previewHeavyList, serviceManager: serviceManager)
        case .empty:
            self.init(previewSeries: [], previewMovies: [], serviceManager: serviceManager)
        case .loading:
            self.init(previewSeries: [], previewMovies: [], isLoadingSeries: true, isLoadingMovies: true, serviceManager: serviceManager)
        case .error(let message):
            self.init(previewSeries: [], previewMovies: [], seriesError: message, moviesError: message, serviceManager: serviceManager)
        }
    }

    convenience init(
        previewSeries: [BazarrSeries] = BazarrSeries.previewList,
        previewMovies: [BazarrMovie] = BazarrMovie.previewList,
        previewEpisodes: [Int: [BazarrEpisode]] = [BazarrSeries.preview.sonarrSeriesId: BazarrEpisode.previewList],
        isLoadingSeries: Bool = false,
        isLoadingMovies: Bool = false,
        isLoadingEpisodes: Bool = false,
        seriesError: String? = nil,
        moviesError: String? = nil,
        episodesError: String? = nil,
        selectedTab: BazarrBrowserTab = .series,
        isConnected: Bool? = true,
        isConnecting: Bool? = nil,
        connectionError: String? = nil,
        serviceManager: ArrServiceManager = .preview(.allConfigured)
    ) {
        self.init(serviceManager: serviceManager)
        series = previewSeries
        movies = previewMovies
        episodes = previewEpisodes
        self.isLoadingSeries = isLoadingSeries
        self.isLoadingMovies = isLoadingMovies
        self.isLoadingEpisodes = isLoadingEpisodes
        self.seriesError = seriesError
        self.moviesError = moviesError
        self.episodesError = episodesError
        filteredSeries = Array(previewSeries.reversed())
        filteredMovies = Array(previewMovies.reversed())
        self.selectedTab = selectedTab
        previewIsConnected = isConnected
        previewIsConnecting = isConnecting
        previewConnectionError = connectionError
        setLibraryItems(previewSeries)
    }
}
#endif
