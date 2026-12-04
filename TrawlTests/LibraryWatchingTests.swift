import Foundation
import Testing
@testable import Trawl

/// Library's Watching row: which titles get a card, who is on it, where they are
/// up to, and what is missing for them to carry on. Each test names the mistake a
/// viewer would see.
@Suite("Library Watching row")
@MainActor
struct LibraryWatchingTests {
    /// Friday 4 December 2026, 12:00 UTC.
    private static let now = Date(timeIntervalSince1970: 1_796_385_600)
    private static let mumsShow = "greys"

    // MARK: Jellyfin shapes

    @Test func jellyfinDatesWithSevenFractionalDigitsParse() throws {
        let precise = try #require(JellyfinWatchDate.parse("2026-12-04T02:42:57.8798633Z"))
        #expect(abs(precise.timeIntervalSince1970 - 1_796_352_177.879) < 0.001)
        #expect(JellyfinWatchDate.parse("2026-12-04T10:00:00.0000000Z") == Date(timeIntervalSince1970: 1_796_378_400))
        #expect(JellyfinWatchDate.parse("2026-12-04T10:00:00Z") == Date(timeIntervalSince1970: 1_796_378_400))
        #expect(JellyfinWatchDate.parse("") == nil)
        #expect(JellyfinWatchDate.parse(nil) == nil)
    }

    /// An episode both finished and being rewatched is where the later play says.
    @Test func anItemInBothListsKeepsItsLaterPlay() throws {
        let finished = try Self.episode(id: "e1", season: 1, number: 1, playedAt: "2026-11-30T10:00:00Z")
        let rewatching = try Self.episode(id: "e1", season: 1, number: 1, playedAt: "2026-12-03T10:00:00Z", played: false, percent: 20)
        let other = try Self.episode(id: "e2", season: 1, number: 2, playedAt: "2026-12-01T10:00:00Z")
        let merged = JellyfinWatchActivity.merged([finished, other, rewatching])
        #expect(merged.map(\.id) == ["e1", "e2"])
        #expect(merged[0].userData?.played == false)
    }

    // MARK: Gaps

    /// The friction this row exists for: Mum finished season 2 and season 3 was
    /// never downloaded.
    @Test func aNextSeasonWithNothingOnDiskSaysSo() throws {
        let cards = try Self.cards(
            viewers: ["Mum": [Self.episode(id: "g227", season: 2, number: 27, playedAt: "2026-12-03T20:00:00Z")]],
            episodes: Self.greysEpisodes(season3Files: [])
        )
        let card = try #require(cards.first)
        #expect(card.title == "Grey's Anatomy")
        #expect(card.positionLabel == "S2 E27")
        #expect(card.next == .init(season: 3, episode: 1))
        #expect(card.gap == .seasonNotDownloaded(season: 3))
        #expect(card.gap?.label == "S3 not downloaded")
        #expect(card.openSeason == 3, "Tapping opens the show at the season they need, not the one they finished.")
    }

    @Test func aMissingEpisodeInAPartlyDownloadedSeasonIsNamed() throws {
        let cards = try Self.cards(
            viewers: ["Mum": [Self.episode(id: "g301", season: 3, number: 1, playedAt: "2026-12-03T20:00:00Z")]],
            episodes: Self.greysEpisodes(season3Files: [1, 3])
        )
        #expect(cards.first?.gap == .episodeMissing(.init(season: 3, episode: 2)))
        #expect(cards.first?.gap?.label == "S3 E2 missing")
    }

    @Test func anEpisodeAlreadyDownloadingIsNotCalledMissing() throws {
        let episodes = Self.greysEpisodes(season3Files: [])
        let s3e1 = try #require(episodes.first { $0.seasonNumber == 3 && $0.episodeNumber == 1 })
        let cards = try Self.cards(
            viewers: ["Mum": [Self.episode(id: "g227", season: 2, number: 27, playedAt: "2026-12-03T20:00:00Z")]],
            episodes: episodes,
            queued: [ArrScopedID(nil, s3e1.id)]
        )
        #expect(cards.first?.gap == .downloading(.init(season: 3, episode: 1)))
    }

    @Test func aShowReadyToCarryOnHasNoBadge() throws {
        let onDisk = try Self.cards(
            viewers: ["Mum": [Self.episode(id: "g301", season: 3, number: 1, playedAt: "2026-12-03T20:00:00Z")]],
            episodes: Self.greysEpisodes(season3Files: [1, 2, 3])
        )
        #expect(onDisk.first?.next == .init(season: 3, episode: 2))
        #expect(onDisk.first?.gap == nil)

        // Caught up with what has aired: S3 E3 is next week.
        let caughtUp = try Self.cards(
            viewers: ["Mum": [Self.episode(id: "g302", season: 3, number: 2, playedAt: "2026-12-03T20:00:00Z")]],
            episodes: Self.greysEpisodes(season3Files: [1, 2], season3E3Airs: "2026-12-10T01:00:00Z")
        )
        #expect(caughtUp.first?.gap == nil, "An episode that hasn't aired isn't missing.")
    }

    /// Episodes load after the row first draws; the season's own counts already
    /// say when none of it is here.
    @Test func beforeEpisodesLoadTheSeasonCountsFlagAnEmptySeason() throws {
        let cards = try Self.cards(
            viewers: ["Mum": [Self.episode(id: "g227", season: 2, number: 27, playedAt: "2026-12-03T20:00:00Z")]],
            episodes: nil
        )
        #expect(cards.first?.next == .init(season: 3, episode: 1))
        #expect(cards.first?.gap == .seasonNotDownloaded(season: 3))

        let midSeason = try Self.cards(
            viewers: ["Mum": [Self.episode(id: "g210", season: 2, number: 10, playedAt: "2026-12-03T20:00:00Z")]],
            episodes: nil
        )
        #expect(midSeason.first?.next == .init(season: 2, episode: 11))
        #expect(midSeason.first?.gap == nil)
    }

    // MARK: Who and what

    @Test func twoViewersOfOneShowShareACardLedByTheLatest() throws {
        let cards = try Self.cards(viewers: [
            "Mum": [Self.episode(id: "g227", season: 2, number: 27, playedAt: "2026-12-03T20:00:00Z")],
            "Dad": [Self.episode(id: "g220", season: 2, number: 20, playedAt: "2026-12-01T20:00:00Z")]
        ], episodes: Self.greysEpisodes(season3Files: []))
        #expect(cards.count == 1)
        #expect(cards.first?.viewers == ["Mum", "Dad"])
        #expect(cards.first?.viewerSummary == "Mum, Dad")
        #expect(cards.first?.positionLabel == "S2 E27")
    }

    @Test func filmsShowHowFarInOrThatTheyWereWatched() throws {
        let cards = try Self.cards(viewers: [
            "Mum": [Self.movie(id: "hf", name: "Happy Feet", tmdb: "9836", playedAt: "2026-12-04T10:00:00Z", played: false, percent: 50)],
            "Kids": [Self.movie(id: "up", name: "Up", tmdb: "14160", playedAt: "2026-12-02T10:00:00Z", played: true)]
        ])
        #expect(cards.map(\.title) == ["Happy Feet", "Up"], "Newest first.")
        #expect(cards[0].positionLabel == "50%")
        #expect(cards[0].progress == 0.5)
        #expect(cards[1].positionLabel == "Watched")
        #expect(cards[1].progress == nil)
        #expect(!cards[0].isSeries)
    }

    @Test func onlyTheLastTwoWeeksOfTheLibraryGetCards() throws {
        let cards = try Self.cards(viewers: ["Mum": [
            // Three weeks ago: abandoned, not being watched.
            Self.movie(id: "up", name: "Up", tmdb: "14160", playedAt: "2026-11-13T10:00:00Z", played: true),
            // On Jellyfin but in neither Sonarr nor Radarr: nothing to open.
            Self.movie(id: "home", name: "Home Videos 2019", tmdb: nil, playedAt: "2026-12-03T10:00:00Z", played: true),
            Self.episode(id: "x1", seriesId: "unknown", seriesName: "Not In Sonarr", season: 1, number: 1, playedAt: "2026-12-03T10:00:00Z")
        ]])
        #expect(cards.isEmpty)
    }

    /// Jellyfin without a TVDB ID on a show still matches by its name - unless two
    /// shows in the library share it.
    @Test func aSeriesWithoutProviderIDsMatchesByAUniqueName() throws {
        let byName = try Self.cards(
            viewers: ["Mum": [Self.episode(id: "b1", seriesId: "no-ids", seriesName: "Bluey", season: 1, number: 3, playedAt: "2026-12-03T10:00:00Z")]],
            extraSeries: [Self.series(id: 7, title: "Bluey", tvdb: 353546)]
        )
        #expect(byName.map(\.title) == ["Bluey"])

        let ambiguous = try Self.cards(
            viewers: ["Mum": [Self.episode(id: "o1", seriesId: "no-ids", seriesName: "The Office", season: 1, number: 1, playedAt: "2026-12-03T10:00:00Z")]],
            extraSeries: [Self.series(id: 8, title: "The Office", tvdb: 73244), Self.series(id: 9, title: "The Office", tvdb: 78107)]
        )
        #expect(ambiguous.isEmpty)
    }

    // MARK: - Fixtures

    private static func cards(
        viewers: [String: [JellyfinWatchItem]],
        episodes: [SonarrEpisode]? = nil,
        queued: Set<ArrScopedID> = [],
        extraSeries: [SonarrSeries] = []
    ) throws -> [LibraryWatchingCard] {
        let greys = try series(id: 1, title: "Grey's Anatomy", tvdb: 73762, seasons: [
            (1, 9, 9, "2005-05-22T00:00:00Z"),
            (2, 27, 27, "2006-05-15T00:00:00Z"),
            (3, 0, 25, "2007-05-17T00:00:00Z")
        ])
        let allSeries = [greys] + extraSeries
        let movies = try [
            movie(id: 5, title: "Happy Feet", year: 2006, tmdb: 9836),
            movie(id: 6, title: "Up", year: 2009, tmdb: 14160)
        ]
        let activity = JellyfinWatchActivity(
            viewers: viewers.keys.sorted().map { JellyfinViewerActivity(viewer: $0, items: viewers[$0] ?? []) },
            seriesProviderIDs: [mumsShow: ["Tvdb": "73762", "Tmdb": "1416"]],
            loadedAt: now
        )
        return LibraryWatching.cards(
            activity: activity,
            series: allSeries.compactMap { ArrLibraryEntry(copies: [$0]) },
            movies: movies.compactMap { ArrLibraryEntry(copies: [$0]) },
            episodes: episodes.map { [ArrScopedID(nil, 1): $0] } ?? [:],
            queuedEpisodes: queued,
            now: now
        )
    }

    /// Seasons 2 and 3 of Grey's Anatomy: season 2 all on disk, season 3 with the
    /// given episodes on disk, all aired unless `season3E3Airs` says otherwise.
    private static func greysEpisodes(season3Files: Set<Int>, season3E3Airs: String? = nil) -> [SonarrEpisode] {
        var list: [SonarrEpisode] = []
        for number in 1...27 {
            list.append(sonarrEpisode(id: 200 + number, season: 2, number: number, hasFile: true, airs: "2006-01-01T01:00:00Z"))
        }
        for number in 1...25 {
            let airs = number == 3 ? (season3E3Airs ?? "2006-09-28T01:00:00Z") : "2006-09-21T01:00:00Z"
            list.append(sonarrEpisode(id: 300 + number, season: 3, number: number, hasFile: season3Files.contains(number), airs: airs))
        }
        return list
    }

    private static func episode(
        id: String,
        seriesId: String = mumsShow,
        seriesName: String = "Grey's Anatomy",
        season: Int,
        number: Int,
        playedAt: String,
        played: Bool = true,
        percent: Double? = nil
    ) throws -> JellyfinWatchItem {
        let percentField = percent.map { #""PlayedPercentage":\#($0),"# } ?? ""
        let json = #"""
        {"Id":"\#(id)","Name":"Episode \#(number)","Type":"Episode","SeriesId":"\#(seriesId)",
         "SeriesName":"\#(seriesName)","IndexNumber":\#(number),"ParentIndexNumber":\#(season),
         "ProviderIds":{"Tvdb":"9\#(season)\#(number)"},
         "UserData":{\#(percentField)"Played":\#(played),"LastPlayedDate":"\#(playedAt)"}}
        """#
        return try JSONDecoder().decode(JellyfinWatchItem.self, from: Data(json.utf8))
    }

    private static func movie(
        id: String,
        name: String,
        tmdb: String?,
        playedAt: String,
        played: Bool,
        percent: Double? = nil
    ) throws -> JellyfinWatchItem {
        let percentField = percent.map { #""PlayedPercentage":\#($0),"# } ?? ""
        let providers = tmdb.map { #"{"Tmdb":"\#($0)"}"# } ?? "{}"
        let json = #"""
        {"Id":"\#(id)","Name":"\#(name)","Type":"Movie","ProviderIds":\#(providers),
         "UserData":{\#(percentField)"Played":\#(played),"LastPlayedDate":"\#(playedAt)"}}
        """#
        return try JSONDecoder().decode(JellyfinWatchItem.self, from: Data(json.utf8))
    }

    private static func series(
        id: Int,
        title: String,
        tvdb: Int,
        seasons: [(number: Int, files: Int, total: Int, previousAiring: String)] = []
    ) throws -> SonarrSeries {
        let seasonJSON = seasons.map { season in
            #"{"seasonNumber":\#(season.number),"monitored":true,"statistics":{"episodeFileCount":\#(season.files),"episodeCount":\#(season.files),"totalEpisodeCount":\#(season.total),"previousAiring":"\#(season.previousAiring)"}}"#
        }.joined(separator: ",")
        let json = #"{"id":\#(id),"title":"\#(title)","tvdbId":\#(tvdb),"seasons":[\#(seasonJSON)]}"#
        return try JSONDecoder().decode(SonarrSeries.self, from: Data(json.utf8))
    }

    private static func movie(id: Int, title: String, year: Int, tmdb: Int) throws -> RadarrMovie {
        let json = #"{"id":\#(id),"title":"\#(title)","year":\#(year),"tmdbId":\#(tmdb)}"#
        return try JSONDecoder().decode(RadarrMovie.self, from: Data(json.utf8))
    }

    private static func sonarrEpisode(id: Int, season: Int, number: Int, hasFile: Bool, airs: String) -> SonarrEpisode {
        let json = #"{"id":\#(id),"seriesId":1,"seasonNumber":\#(season),"episodeNumber":\#(number),"hasFile":\#(hasFile),"airDateUtc":"\#(airs)"}"#
        // swiftlint:disable:next force_try
        return try! JSONDecoder().decode(SonarrEpisode.self, from: Data(json.utf8))
    }
}
