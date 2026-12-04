//
//  LibraryWatching.swift
//  Trawl
//
//  Library's Watching row: what each Jellyfin viewer is partway through or has
//  just watched, matched to Sonarr and Radarr, with what is missing to carry on.
//

import SwiftUI

/// One title someone in the household is watching, matched to the library.
struct LibraryWatchingCard: Identifiable, Equatable {
    nonisolated struct EpisodeNumber: Hashable, Sendable {
        let season: Int
        let episode: Int

        var label: String { "S\(season) E\(episode)" }
    }

    /// Why the viewer can't carry straight on.
    enum Gap: Equatable {
        /// The next episode is in a season with nothing on disk.
        case seasonNotDownloaded(season: Int)
        /// The next episode has aired and is not on disk.
        case episodeMissing(EpisodeNumber)
        /// The next episode is downloading or waiting to import.
        case downloading(EpisodeNumber)

        var label: String {
            switch self {
            case .seasonNotDownloaded(let season): String(localized: "S\(season) not downloaded")
            case .episodeMissing(let next): String(localized: "\(next.label) missing")
            case .downloading(let next): String(localized: "\(next.label) downloading")
            }
        }

        var isDownloading: Bool {
            if case .downloading = self { true } else { false }
        }
    }

    enum Kind: Equatable {
        /// The copy Search acts on, and the episode watched most recently.
        case series(seriesID: Int, instanceID: UUID?, current: EpisodeNumber?)
        case movie
    }

    let id: ArrMergeKey
    let title: String
    let posterURL: URL?
    let kind: Kind
    /// Most recent first.
    let viewers: [String]
    /// 0...1 while partway through; nil once finished.
    let progress: Double?
    let isFinished: Bool
    let lastWatched: Date
    /// Series: the episode after the one being watched, when the library has it.
    let next: EpisodeNumber?
    let gap: Gap?

    var isSeries: Bool {
        if case .series = kind { true } else { false }
    }

    /// "Mum", "Mum, Dad", "Mum, Dad +2".
    var viewerSummary: String {
        let shown = viewers.prefix(2).joined(separator: ", ")
        return viewers.count > 2 ? "\(shown) +\(viewers.count - 2)" : shown
    }

    /// "S2 E27" for a series; "50%" or "Watched" for a film.
    var positionLabel: String? {
        switch kind {
        case .series(_, _, let current):
            return current?.label
        case .movie:
            if let progress { return "\(Int((progress * 100).rounded()))%" }
            return isFinished ? String(localized: "Watched") : nil
        }
    }

    /// The season the series opens at: the one the next episode is in.
    var openSeason: Int? { next?.season }
}

/// Builds the Watching row from Jellyfin's activity and the Arr libraries.
enum LibraryWatching {
    /// Two weeks: long enough to cover a show watched at weekends, short enough
    /// that a series abandoned last month stops asking for its next season.
    static let window: TimeInterval = 14 * 24 * 60 * 60
    static let limit = 12

    private struct Sighting {
        let key: ArrMergeKey
        let viewer: String
        let item: JellyfinWatchItem
        let date: Date
    }

    /// One card per title, newest first. A title on neither Sonarr nor Radarr
    /// gets no card: there is nothing in Trawl to open or search for it.
    static func cards(
        activity: JellyfinWatchActivity?,
        series: [ArrLibraryEntry<SonarrSeries>],
        movies: [ArrLibraryEntry<RadarrMovie>],
        episodes: [ArrScopedID: [SonarrEpisode]],
        queuedEpisodes: Set<ArrScopedID>,
        now: Date
    ) -> [LibraryWatchingCard] {
        guard let activity else { return [] }

        let seriesIndex = SeriesIndex(series)
        let movieIndex = MovieIndex(movies)

        var sightings: [Sighting] = []
        for viewer in activity.viewers {
            for item in viewer.items {
                guard let date = item.lastPlayed,
                      now.timeIntervalSince(date) <= window else { continue }
                let key: ArrMergeKey?
                if item.isEpisode {
                    let providers = item.seriesId.flatMap { activity.seriesProviderIDs[$0] } ?? [:]
                    key = seriesIndex.match(providers: providers, name: item.seriesName)
                } else if item.isMovie {
                    key = movieIndex.match(item)
                } else {
                    key = nil
                }
                if let key {
                    sightings.append(Sighting(key: key, viewer: viewer.viewer, item: item, date: date))
                }
            }
        }

        let grouped = Dictionary(grouping: sightings, by: \.key)
        let cards = grouped.compactMap { key, group -> LibraryWatchingCard? in
            let ordered = group.sorted { $0.date > $1.date }
            guard let lead = ordered.first else { return nil }
            var viewers: [String] = []
            for sighting in ordered where !viewers.contains(sighting.viewer) {
                viewers.append(sighting.viewer)
            }
            let played = lead.item.userData?.played == true
            let percent = lead.item.userData?.playedPercentage ?? 0
            let progress = !played && percent > 0 ? min(percent / 100, 1) : nil

            if let entry = seriesIndex.entries[key] {
                let primary = entry.primary
                let current: LibraryWatchingCard.EpisodeNumber? = {
                    guard let season = lead.item.parentIndexNumber, let episode = lead.item.indexNumber else { return nil }
                    return .init(season: season, episode: episode)
                }()
                let seriesEpisodes = episodes[ArrScopedID(primary.instanceID, primary.id)]
                let next = current.flatMap {
                    episode(after: $0, episodes: seriesEpisodes, seasons: primary.seasons)
                }
                let gap = next.flatMap {
                    self.gap(
                        for: $0,
                        episodes: seriesEpisodes,
                        seasons: primary.seasons,
                        isQueued: { id in
                            queuedEpisodes.contains(ArrScopedID(primary.instanceID, id))
                                || primary.instanceID == nil && queuedEpisodes.contains { $0.id == id }
                        },
                        now: now
                    )
                }
                return LibraryWatchingCard(
                    id: key,
                    title: primary.title,
                    posterURL: primary.posterURL,
                    kind: .series(seriesID: primary.id, instanceID: primary.instanceID, current: current),
                    viewers: viewers,
                    progress: progress,
                    isFinished: played,
                    lastWatched: lead.date,
                    next: next,
                    gap: gap
                )
            }
            if let entry = movieIndex.entries[key] {
                return LibraryWatchingCard(
                    id: key,
                    title: entry.primary.title,
                    posterURL: entry.primary.posterURL,
                    kind: .movie,
                    viewers: viewers,
                    progress: progress,
                    isFinished: played,
                    lastWatched: lead.date,
                    next: nil,
                    gap: nil
                )
            }
            return nil
        }

        return Array(
            cards
                .sorted { $0.lastWatched == $1.lastWatched ? $0.title < $1.title : $0.lastWatched > $1.lastWatched }
                .prefix(limit)
        )
    }

    /// The episode after `current`, skipping specials. Sonarr's episode list says
    /// exactly; until it has loaded, the season's size says whether `current` was
    /// its last.
    static func episode(
        after current: LibraryWatchingCard.EpisodeNumber,
        episodes: [SonarrEpisode]?,
        seasons: [SonarrSeason]?
    ) -> LibraryWatchingCard.EpisodeNumber? {
        guard current.season > 0 else { return nil }
        if let episodes, !episodes.isEmpty {
            let following = episodes
                .filter { $0.seasonNumber > 0 && ($0.seasonNumber, $0.episodeNumber) > (current.season, current.episode) }
                .min { ($0.seasonNumber, $0.episodeNumber) < ($1.seasonNumber, $1.episodeNumber) }
            return following.map { .init(season: $0.seasonNumber, episode: $0.episodeNumber) }
        }
        guard let seasons else { return nil }
        let size = seasons.first { $0.seasonNumber == current.season }?.statistics?.totalEpisodeCount ?? 0
        if current.episode < size {
            return .init(season: current.season, episode: current.episode + 1)
        }
        guard let nextSeason = seasons.map(\.seasonNumber).filter({ $0 > current.season }).min() else { return nil }
        return .init(season: nextSeason, episode: 1)
    }

    /// Whether the next episode is there to watch. Nothing is said about an
    /// episode that hasn't aired, or one already on disk.
    static func gap(
        for next: LibraryWatchingCard.EpisodeNumber,
        episodes: [SonarrEpisode]?,
        seasons: [SonarrSeason]?,
        isQueued: (Int) -> Bool,
        now: Date
    ) -> LibraryWatchingCard.Gap? {
        if let episodes, !episodes.isEmpty {
            guard let episode = episodes.first(where: {
                $0.seasonNumber == next.season && $0.episodeNumber == next.episode
            }) else { return nil }
            if episode.hasFile == true { return nil }
            if isQueued(episode.id) { return .downloading(next) }
            guard SonarrEpisodeProgress.hasAired(episode, now: now) else { return nil }
            let season = episodes.filter { $0.seasonNumber == next.season }
            return season.contains { $0.hasFile == true }
                ? .episodeMissing(next)
                : .seasonNotDownloaded(season: next.season)
        }
        // Before the episodes arrive the season's own counts can still say that
        // none of an aired season is here - the gap that matters most.
        guard let stats = seasons?.first(where: { $0.seasonNumber == next.season })?.statistics,
              (stats.episodeFileCount ?? 0) == 0,
              stats.previousAiring != nil else { return nil }
        return .seasonNotDownloaded(season: next.season)
    }

    /// The series copies whose episodes the row needs, for prefetching.
    static func seriesCopies(in cards: [LibraryWatchingCard]) -> [ArrScopedID] {
        cards.compactMap { card in
            guard case .series(let id, let instanceID, _) = card.kind else { return nil }
            return ArrScopedID(instanceID, id)
        }
    }

    // MARK: Matching

    /// Matching happens here rather than on the server: Jellyfin ignores its own
    /// provider-ID filter on some servers, and the libraries are already loaded.
    private struct SeriesIndex {
        let entries: [ArrMergeKey: ArrLibraryEntry<SonarrSeries>]
        private var byTvdb: [Int: ArrMergeKey] = [:]
        private var byTitle: [String: ArrMergeKey] = [:]

        init(_ series: [ArrLibraryEntry<SonarrSeries>]) {
            entries = Dictionary(series.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var titles: [String: [ArrMergeKey]] = [:]
            for entry in series {
                for copy in entry.copies {
                    if let tvdb = copy.tvdbId, tvdb > 0 { byTvdb[tvdb] = entry.id }
                }
                titles[LibraryWatching.normalized(entry.primary.title), default: []].append(entry.id)
            }
            // A title two series share ("The Office", UK and US) is no match at all.
            byTitle = titles.compactMapValues { $0.count == 1 ? $0[0] : nil }
        }

        func match(providers: [String: String], name: String?) -> ArrMergeKey? {
            let tvdb = providers.first { $0.key.caseInsensitiveCompare("Tvdb") == .orderedSame }?.value
            if let tvdb = tvdb.flatMap(Int.init), let key = byTvdb[tvdb] { return key }
            return name.flatMap { byTitle[LibraryWatching.normalized($0)] }
        }
    }

    private struct MovieIndex {
        let entries: [ArrMergeKey: ArrLibraryEntry<RadarrMovie>]
        private var byTmdb: [Int: ArrMergeKey] = [:]
        private var byImdb: [String: ArrMergeKey] = [:]
        private var byTitleYear: [String: ArrMergeKey] = [:]

        init(_ movies: [ArrLibraryEntry<RadarrMovie>]) {
            entries = Dictionary(movies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for entry in movies {
                for copy in entry.copies {
                    if let tmdb = copy.tmdbId, tmdb > 0 { byTmdb[tmdb] = entry.id }
                    if let imdb = copy.imdbId, !imdb.isEmpty { byImdb[imdb.lowercased()] = entry.id }
                }
                let primary = entry.primary
                byTitleYear[LibraryWatching.titleYear(primary.title, primary.year)] = entry.id
            }
        }

        func match(_ item: JellyfinWatchItem) -> ArrMergeKey? {
            if let tmdb = item.providerID("Tmdb").flatMap(Int.init), let key = byTmdb[tmdb] { return key }
            if let imdb = item.providerID("Imdb"), let key = byImdb[imdb.lowercased()] { return key }
            guard let name = item.name else { return nil }
            return byTitleYear[LibraryWatching.titleYear(name, item.productionYear)]
        }
    }

    fileprivate static func normalized(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    fileprivate static func titleYear(_ title: String, _ year: Int?) -> String {
        "\(normalized(title))#\(year.map(String.init) ?? "")"
    }
}

/// Where a series card opens: the show, at the season the next episode is in.
struct LibraryWatchingDestination: Hashable {
    let key: ArrMergeKey
    let season: Int?
}

/// The row itself: a shelf of posters, as Search's Recently Viewed is.
struct LibraryWatchingRow: View {
    let cards: [LibraryWatchingCard]
    let seriesViewModel: SonarrViewModel?
    @Environment(\.horizontalSizeClass) private var hSizeClass

    private var posterWidth: CGFloat { hSizeClass == .regular ? 150 : 120 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Search's Recently Viewed header, so the two shelves read as one kind.
            HStack(spacing: 6) {
                Image(systemName: "play.tv")
                    .foregroundStyle(.secondary)
                Text("Watching")
                    .font(.title3)
                    .fontWeight(.bold)
            }
            .padding(.horizontal, 16)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(cards) { card in
                        link(for: card)
                            .buttonStyle(.plain)
                            .contextMenu { actions(for: card) }
                    }
                }
                .padding(.horizontal, 16)
            }
            .horizontalSoftEdges()
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library-watching")
    }

    @ViewBuilder
    private func link(for card: LibraryWatchingCard) -> some View {
        if card.isSeries {
            NavigationLink(value: LibraryWatchingDestination(key: card.id, season: card.openSeason)) {
                label(for: card)
            }
        } else {
            NavigationLink(value: card.id) {
                label(for: card)
            }
        }
    }

    private func label(for card: LibraryWatchingCard) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ArrArtworkView(url: card.posterURL, contentMode: .fill) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: card.isSeries ? "tv" : "film")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                    }
            }
            .frame(width: posterWidth, height: posterWidth * 1.5)
            .overlay(alignment: .bottom) {
                if let progress = card.progress {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.black.opacity(0.45))
                            Rectangle().fill(Color.accentColor).frame(width: proxy.size.width * progress)
                        }
                    }
                    .frame(height: 4)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 3) {
                Text(card.title)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)

                Text([card.viewerSummary, card.positionLabel].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if let gap = card.gap {
                    let tint: Color = gap.isDownloading ? .blue : .orange
                    Text(gap.label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(tint.opacity(0.15), in: Capsule())
                }
            }
            .frame(width: posterWidth, alignment: .leading)
            .padding(.top, 6)
            .padding(.horizontal, 2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("library-watching-card")
    }

    // MARK: - Long-press

    /// Only what Sonarr is missing: nothing to search for a show that is ready to
    /// carry on, or one whose next episode is already downloading.
    @ViewBuilder
    private func actions(for card: LibraryWatchingCard) -> some View {
        if case .series(let seriesID, let instanceID, _) = card.kind,
           let next = card.next, let gap = card.gap, !gap.isDownloading,
           let viewModel = seriesViewModel {
            Button {
                searchSeason(next.season, seriesID: seriesID, instanceID: instanceID, title: card.title, in: viewModel)
            } label: {
                Label("Search Season \(next.season)", systemImage: "magnifyingglass")
            }
            Button {
                searchEpisode(next, seriesID: seriesID, instanceID: instanceID, title: card.title, in: viewModel)
            } label: {
                Label {
                    Text("Search Next Episode")
                    Text(next.label)
                } icon: {
                    Image(systemName: "arrow.down.circle")
                }
            }
        }
    }

    private func searchSeason(_ season: Int, seriesID: Int, instanceID: UUID?, title: String, in viewModel: SonarrViewModel) {
        Task {
            guard await viewModel.searchSeason(seriesId: seriesID, seasonNumber: season, instanceID: instanceID) else { return }
            InAppNotificationCenter.shared.showSuccess(
                title: "Search Queued",
                message: "\(title) season \(season) was sent to Sonarr."
            )
        }
    }

    private func searchEpisode(
        _ next: LibraryWatchingCard.EpisodeNumber,
        seriesID: Int,
        instanceID: UUID?,
        title: String,
        in viewModel: SonarrViewModel
    ) {
        Task {
            await viewModel.prefetchEpisodes(for: [ArrScopedID(instanceID, seriesID)])
            guard let episode = viewModel.episodes(forSeries: seriesID, on: instanceID).first(where: {
                $0.seasonNumber == next.season && $0.episodeNumber == next.episode
            }) else {
                InAppNotificationCenter.shared.showError(
                    title: "Search Failed",
                    message: "Sonarr has no \(next.label) for \(title)."
                )
                return
            }
            await viewModel.searchEpisode(episode)
            guard viewModel.error?.isEmpty ?? true else { return }
            SonarrSeriesQuickActions.announce(.searched(episode.id, identifier: episode.episodeIdentifier), title: title)
        }
    }
}
