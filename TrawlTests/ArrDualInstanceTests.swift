import Foundation
import Network
import SwiftData
import Testing
@testable import Trawl

/// The blended library: two Sonarr and two Radarr servers presented as one list,
/// with server identity kept as provenance rather than as a navigation axis.
///
/// These tests pin the parts that are silently wrong rather than loudly broken.
/// Two *arr servers hand out the same small integer IDs for different titles, so
/// every failure mode here looks like success: a delete that removes the wrong
/// film, a badge that names the wrong server, a search dispatched to the server
/// that wasn't missing anything.
@Suite("Arr dual instance")
@MainActor
struct ArrDualInstanceTests {

    // MARK: - Quality tiers

    @Test("A server's badge is its declared tier, not its name")
    func badgeComesFromTheDeclaredTier() {
        // An earlier pass parsed the tier out of whatever the user had named
        // the server. That worked for "4K Radarr" and produced nonsense for
        // "Radarr (big box)". The tier is declared at setup instead.
        let refs = ArrInstanceRef.make(
            from: [
                (id: UUID(), displayName: "Radarr (big box)", tier: .uhd),
                (id: UUID(), displayName: "spare", tier: .hd)
            ],
            serviceType: .radarr
        )
        #expect(refs.map(\.shortLabel) == ["Default", "4K"])
        #expect(refs.map(\.displayName) == ["spare", "Radarr (big box)"])
    }

    @Test("HD always sorts and colours before 4K, whatever order they were added")
    func tierDrivesOrderingNotInsertionOrder() {
        // "The blue one" has to be the same server on every screen, so the badge
        // position comes from the tier rather than from which was configured first.
        let refs = ArrInstanceRef.make(
            from: [
                (id: UUID(), displayName: "Second", tier: .uhd),
                (id: UUID(), displayName: "First", tier: .hd)
            ],
            serviceType: .sonarr
        )
        #expect(refs.map(\.shortLabel) == ["Default", "4K"])
        #expect(refs.map(\.ordinal) == [0, 1])
    }

    @Test("There are exactly as many instance slots as there are tiers")
    func theCapIsAConsequenceOfTheTiers() {
        // The two-instance limit is not a separate rule: a third server would have
        // no tier to hold and no badge to wear.
        #expect(ArrInstanceRef.maxInstancesPerServiceType == ArrQualityTier.allCases.count)
        #expect(ArrQualityTier.allCases.map(\.label) == ["Default", "4K"])
    }

    // MARK: - Availability pills

    @Test("Availability says which tiers hold the title", arguments: [
        ([ArrQualityTier.hd, .uhd], true, "Available Default & 4K"),
        ([.hd], true, "Available"),
        ([.uhd], true, "Available 4K"),
        ([], true, "Missing")
    ])
    func availabilityLabelNamesTheTiers(tiers: [ArrQualityTier], showsTiers: Bool, expected: String) {
        #expect(
            ArrAvailabilityPill.label(availableTiers: tiers, showsTiers: showsTiers, unavailableStatus: "Missing")
                == expected
        )
    }

    @Test("A single-server library says only Available")
    func availabilityOmitsTiersWithOneServer() {
        // Naming a tier on a one-server setup implies a 4K library that does not
        // exist.
        #expect(
            ArrAvailabilityPill.label(availableTiers: [.hd], showsTiers: false, unavailableStatus: "Missing")
                == "Available"
        )
    }

    @Test("Tiers are named in HD-then-4K order however the copies arrive")
    func availabilityLabelIsOrderIndependent() {
        #expect(
            ArrAvailabilityPill.label(availableTiers: [.uhd, .hd], showsTiers: true, unavailableStatus: "Missing")
                == "Available Default & 4K"
        )
    }

    @Test("Availability is matched by server, not by position")
    func availabilityTiersAreMatchedByInstance() throws {
        // A filtered or partially-loaded library hands back fewer refs than
        // copies. Zipping them would then label a copy with the wrong server - and
        // "Available 4K" on a film that only exists in HD is the worst kind of
        // wrong, because it looks right.
        let hd = ArrInstanceRef.preview(.radarr, tier: .hd)
        let uhd = ArrInstanceRef.preview(.radarr, tier: .uhd)
        let entry = try #require([
            try Self.movie(id: 1, title: "Dune", tmdbId: 438_631, hasFile: false).stamped(with: hd.id),
            try Self.movie(id: 4, title: "Dune", tmdbId: 438_631, hasFile: true).stamped(with: uhd.id)
        ].mergedByTitle().first)

        #expect(entry.availableTiers(from: [hd, uhd]) { $0.hasFile == true } == [.uhd])
        // Only the HD server visible: the 4K copy contributes nothing.
        #expect(entry.availableTiers(from: [hd]) { $0.hasFile == true } == [])
    }

    @Test("A single-server library row says Available when the title has a file")
    func singleServerAvailability() throws {
        // One server means no badge refs at all. This used to return no tiers, so
        // every downloaded title on a one-server setup read "Not downloaded".
        let entry = try #require([
            try Self.movie(id: 1, title: "Dune", tmdbId: 438_631, hasFile: true)
        ].mergedByTitle().first)
        let tiers = entry.availableTiers(from: []) { $0.hasFile == true }
        #expect(ArrAvailabilityPill.label(availableTiers: tiers, showsTiers: false, unavailableStatus: "Missing") == "Available")

        let missing = try #require([
            try Self.movie(id: 2, title: "Arrival", tmdbId: 329_865, hasFile: false)
        ].mergedByTitle().first)
        #expect(missing.availableTiers(from: []) { $0.hasFile == true } == [])
    }

    // MARK: - Identity

    @Test("A movie's identity is its server plus its ID, not its ID alone")
    func movieIdentityIncludesTheServer() throws {
        // This is the correctness core of the whole change. Both Radarr servers
        // number their libraries from 1, so ID-only equality makes the HD copy of
        // one film compare equal to the 4K copy of a different one - and a merged
        // list then renders, selects and deletes the wrong rows.
        let hd = UUID()
        let uhd = UUID()
        let a = try Self.movie(id: 7, title: "Dune", tmdbId: 438_631).stamped(with: hd)
        let b = try Self.movie(id: 7, title: "Sinners", tmdbId: 1_233_413).stamped(with: uhd)
        let aAgain = try Self.movie(id: 7, title: "Dune", tmdbId: 438_631).stamped(with: hd)

        #expect(a != b)
        #expect(a == aAgain)
        #expect(Set([a, b]).count == 2)
    }

    @Test("A series' identity is its server plus its ID")
    func seriesIdentityIncludesTheServer() throws {
        let hd = UUID()
        let uhd = UUID()
        let a = try Self.series(id: 3, title: "Severance", tvdbId: 371_980).stamped(with: hd)
        let b = try Self.series(id: 3, title: "Andor", tvdbId: 368_051).stamped(with: uhd)

        #expect(a != b)
        #expect(Set([a, b]).count == 2)
    }

    @Test("Provenance is never sent back to a server")
    func instanceIDIsNotEncoded() throws {
        // instanceID is Trawl's own bookkeeping. Radarr's update endpoint takes the
        // whole movie back, so an encoded instanceID would be posted to the server
        // on every edit.
        let movie = try Self.movie(id: 1, title: "Dune", tmdbId: 438_631)
            .stamped(with: UUID())
        let data = try JSONEncoder().encode(movie)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["instanceID"] == nil)
        #expect(object["instanceId"] == nil)
    }

    @Test("An edit keeps the movie on the server it came from")
    func editPreservesProvenance() throws {
        let instance = UUID()
        let edited = try Self.movie(id: 1, title: "Dune", tmdbId: 438_631)
            .stamped(with: instance)
            .updatingForEdit(
                monitored: false,
                qualityProfileId: 2,
                minimumAvailability: "released",
                rootFolderPath: "/movies",
                tags: []
            )
        // Losing it here would leave the next command on the edited value unrouted.
        #expect(edited.instanceID == instance)
    }

    @Test("Editing monitored seasons preserves the other seasons and server identity")
    func editSeriesStagesSelectedSeasons() throws {
        let json = #"{"id":7,"title":"Off Campus","qualityProfileId":1,"seriesType":"standard","seasonFolder":true,"rootFolderPath":"/tv","seasons":[{"seasonNumber":0,"monitored":false},{"seasonNumber":1,"monitored":true},{"seasonNumber":2,"monitored":true}]}"#
        let instanceID = UUID()
        let series = try JSONDecoder().decode(SonarrSeries.self, from: Data(json.utf8)).stamped(with: instanceID)
        let selectedSeasons = series.seasons?.map { season in
            SonarrSeason(seasonNumber: season.seasonNumber, monitored: season.seasonNumber == 1, statistics: season.statistics)
        }

        let edited = series.updatingForEdit(
            monitored: true,
            qualityProfileId: 1,
            seriesType: "standard",
            seasonFolder: true,
            rootFolderPath: "/tv",
            tags: [],
            seasons: selectedSeasons
        )

        #expect(edited.instanceID == instanceID)
        #expect(edited.seasons?.map(\.monitored) == [false, true, false])
        #expect(series.seasons?.map(\.monitored) == [false, true, true])
    }

    // MARK: - Merging

    @Test("The same film on two servers becomes one row carrying both copies")
    func sameFilmOnBothServersMergesIntoOneEntry() throws {
        let hd = UUID()
        let uhd = UUID()
        let union = [
            try Self.movie(id: 1, title: "Dune", tmdbId: 438_631).stamped(with: hd),
            try Self.movie(id: 9, title: "Sinners", tmdbId: 1_233_413).stamped(with: hd),
            try Self.movie(id: 4, title: "Dune", tmdbId: 438_631).stamped(with: uhd)
        ]

        let entries = union.mergedByTitle()

        #expect(entries.count == 2)
        let dune = try #require(entries.first { $0.primary.title == "Dune" })
        #expect(dune.copies.count == 2)
        // Copies keep the order the union arrived in, which is configured server
        // order - that is what makes `primary`, and so the rendered row, stable
        // across refreshes.
        #expect(dune.copies.map(\.instanceID) == [hd, uhd])
        #expect(dune.isOnMultipleInstances == true)
        #expect(entries.first { $0.primary.title == "Sinners" }?.isOnMultipleInstances == false)
    }

    @Test("Two different films sharing a library ID stay two rows")
    func differentFilmsWithTheSameLibraryIDDoNotMerge() throws {
        // The failure this guards is invisible without external IDs: both servers
        // call something id 1, and merging on the library ID would fuse unrelated
        // films into one row.
        let union = [
            try Self.movie(id: 1, title: "Dune", tmdbId: 438_631).stamped(with: UUID()),
            try Self.movie(id: 1, title: "Sinners", tmdbId: 1_233_413).stamped(with: UUID())
        ]
        #expect(union.mergedByTitle().count == 2)
    }

    @Test("A remake does not merge into its original")
    func sameTitleDifferentYearDoesNotMerge() throws {
        // With no external ID the merge falls back to title, and title alone would
        // collapse The Thing (1982) into The Thing (2011).
        let union = [
            try Self.movie(id: 1, title: "The Thing", tmdbId: nil, year: 1982).stamped(with: UUID()),
            try Self.movie(id: 2, title: "The Thing", tmdbId: nil, year: 2011).stamped(with: UUID())
        ]
        #expect(union.mergedByTitle().count == 2)
    }

    @Test("The same title with no external ID merges only with an equally yearless copy")
    func titleFallbackMergesOnTitleAndYear() throws {
        let union = [
            try Self.movie(id: 1, title: "The Thing", tmdbId: nil, year: 1982).stamped(with: UUID()),
            try Self.movie(id: 7, title: "the  thing", tmdbId: nil, year: 1982).stamped(with: UUID())
        ]
        #expect(union.mergedByTitle().count == 1)
    }

    @Test("Series merge on TVDb")
    func seriesMergeOnTvdb() throws {
        let union = [
            try Self.series(id: 1, title: "Severance", tvdbId: 371_980).stamped(with: UUID()),
            try Self.series(id: 8, title: "Severance", tvdbId: 371_980).stamped(with: UUID())
        ]
        #expect(union.mergedByTitle().count == 1)
    }

    @Test("A Sonarr and a Radarr entry can never collide")
    func mergeKeysAreScopedToTheirService() throws {
        // Both keys would otherwise be "…:12345" and could collide in a navigation
        // path, pushing a movie detail for a series.
        let movie = try Self.movie(id: 1, title: "Shared", tmdbId: 12_345)
        let series = try Self.series(id: 1, title: "Shared", tvdbId: 12_345)
        #expect(movie.mergeKey != series.mergeKey)
    }

    @Test("An entry resolves the copy a library ID belongs to")
    func entryResolvesCopyByLibraryID() throws {
        let hd = UUID()
        let uhd = UUID()
        let entry = try #require([
            try Self.movie(id: 1, title: "Dune", tmdbId: 438_631).stamped(with: hd),
            try Self.movie(id: 4, title: "Dune", tmdbId: 438_631).stamped(with: uhd)
        ].mergedByTitle().first)

        // This is how an ID-only entry point - a widget, a Siri intent, a Seerr
        // deep link - lands on the same screen as tapping the merged row.
        #expect(entry.copy(withLibraryID: 4)?.instanceID == uhd)
        #expect(entry.copy(on: hd)?.id == 1)
        #expect(entry.copy(withLibraryID: 99) == nil)
    }

    // MARK: - Instance filter

    @Test("An unconfigured filter shows everything")
    func filterDefaultsToShowingEverything() {
        let filter = ArrInstanceFilterState()
        #expect(filter.isIncluded(UUID(), serviceType: .radarr))
        #expect(filter.isShowingAll(.radarr))
    }

    @Test("Hiding a server removes only its items")
    func filterRemovesOnlyTheHiddenServersItems() throws {
        let hd = UUID()
        let uhd = UUID()
        var filter = ArrInstanceFilterState()
        let didHide = filter.setIncluded(false, instanceID: uhd, serviceType: .radarr, available: [hd, uhd])
        #expect(didHide)

        let items = [
            try Self.movie(id: 1, title: "HD", tmdbId: 1).stamped(with: hd),
            try Self.movie(id: 2, title: "4K", tmdbId: 2).stamped(with: uhd)
        ]
        #expect(filter.apply(to: items, serviceType: .radarr).map(\.title) == ["HD"])
    }

    @Test("Hiding the last visible server is refused")
    func filterRefusesToHideEverything() {
        // An empty library with the control that emptied it is a dead end, and the
        // filter has no UI yet, so there would be nothing to undo it with.
        let only = UUID()
        var filter = ArrInstanceFilterState()
        let didHide = filter.setIncluded(false, instanceID: only, serviceType: .radarr, available: [only])
        #expect(didHide == false)
        #expect(filter.isIncluded(only, serviceType: .radarr))
    }

    @Test("Narrowing to one server hides the other")
    func filterCanNarrowToASingleServer() {
        let hd = UUID()
        let uhd = UUID()
        var filter = ArrInstanceFilterState()
        filter.setOnly(instanceID: uhd, serviceType: .radarr, available: [hd, uhd])
        #expect(filter.isIncluded(uhd, serviceType: .radarr))
        #expect(filter.isIncluded(hd, serviceType: .radarr) == false)

        filter.includeAll(serviceType: .radarr)
        #expect(filter.isShowingAll(.radarr))
    }

    @Test("Items with no server survive the filter")
    func filterKeepsUnstampedItems() throws {
        // Lookup results, previews and fixtures belong to no server. Treating
        // "unknown" as "excluded" would make discover results vanish whenever a
        // filter happened to be set.
        let hidden = UUID()
        let kept = UUID()
        var filter = ArrInstanceFilterState()
        filter.setOnly(instanceID: kept, serviceType: .radarr, available: [hidden, kept])
        #expect(filter.isIncluded(hidden, serviceType: .radarr) == false)
        let lookupResult = try Self.movie(id: 0, title: "Not in library", tmdbId: 5)
        #expect(filter.apply(to: [lookupResult], serviceType: .radarr).count == 1)
    }

    @Test("A filter for a service is independent of the other service")
    func filterIsPerService() {
        let radarrID = UUID()
        let otherRadarrID = UUID()
        var filter = ArrInstanceFilterState()
        filter.setOnly(instanceID: otherRadarrID, serviceType: .radarr, available: [radarrID, otherRadarrID])
        #expect(filter.isIncluded(radarrID, serviceType: .radarr) == false)
        #expect(filter.isShowingAll(.sonarr))
        #expect(filter.isIncluded(radarrID, serviceType: .sonarr))
    }

    @Test("A removed server's exclusion is pruned")
    func filterPrunesDeletedServers() {
        // Without this, deleting and re-adding a server would silently inherit the
        // old hide, and removed UUIDs would accumulate in preferences forever.
        let gone = UUID()
        let kept = UUID()
        var filter = ArrInstanceFilterState()
        filter.setOnly(instanceID: kept, serviceType: .radarr, available: [gone, kept])
        #expect(filter.excludedInstanceIDs(for: .radarr) == [gone])

        filter.prune(keeping: [kept], serviceType: .radarr)
        #expect(filter.isShowingAll(.radarr))
    }

    @Test("A saved filter round-trips, and a corrupt one fails open")
    func filterPersistence() throws {
        let defaults = try #require(UserDefaults(suiteName: "ArrDualInstanceTests.filter"))
        defaults.removePersistentDomain(forName: "ArrDualInstanceTests.filter")

        let hidden = UUID()
        let kept = UUID()
        var filter = ArrInstanceFilterState()
        filter.setOnly(instanceID: kept, serviceType: .sonarr, available: [hidden, kept])
        filter.save(to: defaults)
        #expect(ArrInstanceFilterState.load(from: defaults).excludedInstanceIDs(for: .sonarr) == [hidden])

        // A corrupt preference should cost the user their filter, not their library.
        defaults.set(Data("not json".utf8), forKey: ArrInstanceFilterState.defaultsKey)
        #expect(ArrInstanceFilterState.load(from: defaults).isShowingAll(.sonarr))

        defaults.removePersistentDomain(forName: "ArrDualInstanceTests.filter")
    }

    @Test("A partial add stays open and retries only the failed server")
    func partialAddRetriesOnlyFailures() async {
        let hd = ArrInstanceRef(id: UUID(), serviceType: .radarr, displayName: "Movies", tier: .hd)
        let uhd = ArrInstanceRef(id: UUID(), serviceType: .radarr, displayName: "Movies 4K", tier: .uhd)
        let state = ArrAddDestinationState(serviceType: .radarr)
        state.destination = .everyCandidate
        state.profileByInstance = [hd.id: 1, uhd.id: 2]
        state.rootFolderByInstance = [hd.id: "/hd", uhd.id: "/4k"]

        var attempts: [UUID] = []
        let notificationsBefore = InAppNotificationCenter.shared.recentNotifications.count
        let firstSucceeded = await state.execute(targets: [hd, uhd], itemName: "Arrival") { target, _, _ in
            attempts.append(target.id)
            return target.id == hd.id
        }

        #expect(firstSucceeded == false)
        #expect(attempts == [hd.id, uhd.id])
        #expect(state.destination == .instance(uhd.id))
        #expect(state.failureMessage?.contains(uhd.qualifiedLabel) == true)
        #expect(InAppNotificationCenter.shared.recentNotifications.count == notificationsBefore + 1)
        #expect(InAppNotificationCenter.shared.recentNotifications.first?.title == "Add Failed")

        let retryTargets = state.targets(in: [hd, uhd])
        let retrySucceeded = await state.execute(targets: retryTargets, itemName: "Arrival") { target, _, _ in
            attempts.append(target.id)
            return true
        }

        #expect(retrySucceeded)
        #expect(attempts == [hd.id, uhd.id, uhd.id])
        #expect(state.failureMessage == nil)
        // The success is the user's own tap confirmed: a banner, not a log entry.
        // The failure before it stays the newest thing in the log.
        #expect(InAppNotificationCenter.shared.recentNotifications.count == notificationsBefore + 1)
        #expect(InAppNotificationCenter.shared.recentNotifications.first?.title == "Add Failed")
    }

    /// The regression the search journey caught: a 500 from Sonarr reached the sheet
    /// as "Could not add to Sonarr", with the server's own words dropped. The reason
    /// lives in `ArrLibraryViewModel.error`, which is shared library state that the
    /// next library reload clears - so reading it a moment later, or at render time,
    /// frequently finds nothing. It has to be taken at the point of failure.
    @Test("A failed add keeps the reason the server gave, read at the point of failure")
    func failureMessageKeepsTheServersReason() async {
        let hd = ArrInstanceRef(id: UUID(), serviceType: .sonarr, displayName: "Sonarr", tier: .hd)
        let state = ArrAddDestinationState(serviceType: .sonarr)
        state.destination = .instance(hd.id)
        state.profileByInstance = [hd.id: 1]
        state.rootFolderByInstance = [hd.id: "/tv"]

        // Stands in for the view model: set when the add fails, wiped by the library
        // reload that follows it.
        var liveError: String? = nil
        let succeeded = await state.execute(
            targets: [hd],
            itemName: "Arrival",
            failureReason: { liveError }
        ) { _, _, _ in
            liveError = "Server error (500): Sonarr rejected the add."
            return false
        }
        liveError = nil

        #expect(succeeded == false)
        #expect(state.failureMessage?.contains(hd.qualifiedLabel) == true)
        #expect(state.failureMessage?.contains("Server error (500): Sonarr rejected the add.") == true)
        #expect(state.failureMessage?.contains("retry") == true)
    }

    /// With nothing to add, the message is the summary alone rather than a stray
    /// double space where a reason would have gone.
    @Test("A failed add with no reason available reads normally")
    func failureMessageWithoutAReason() async {
        let hd = ArrInstanceRef(id: UUID(), serviceType: .sonarr, displayName: "Sonarr", tier: .hd)
        let state = ArrAddDestinationState(serviceType: .sonarr)
        state.profileByInstance = [hd.id: 1]
        state.rootFolderByInstance = [hd.id: "/tv"]

        _ = await state.execute(targets: [hd]) { _, _, _ in false }
        #expect(state.failureMessage?.contains("  ") == false)
    }

    // MARK: - Capacity

    @Test("Sonarr and Radarr are tiered; Prowlarr and Bazarr are not")
    func instanceLimits() {
        #expect(ArrSetupViewModel.usesQualityTiers(.sonarr))
        #expect(ArrSetupViewModel.usesQualityTiers(.radarr))
        #expect(ArrSetupViewModel.usesQualityTiers(.prowlarr) == false)
        #expect(ArrSetupViewModel.usesQualityTiers(.bazarr) == false)
        #expect(ArrSetupViewModel.instanceLimit(for: .sonarr) == 2)
        #expect(ArrSetupViewModel.instanceLimit(for: .prowlarr) == nil)
    }

    /// Bazarr carries no tier, so its cap cannot be derived from one - but it is
    /// still configured against an *arr pair, one Bazarr per pair, so it tops out
    /// where they do. Left as `nil` it meant *unlimited*: a third Bazarr could be
    /// added with no server left for it to mirror, and the linked-apps screen has
    /// room for two.
    @Test("Bazarr is capped at two even though it has no tiers")
    func bazarrIsCappedAtTwo() {
        #expect(ArrSetupViewModel.usesQualityTiers(.bazarr) == false)
        #expect(ArrSetupViewModel.instanceLimit(for: .bazarr) == 2)
        // Tied to the tier count rather than a literal, so the two cannot drift.
        #expect(
            ArrSetupViewModel.instanceLimit(for: .bazarr)
                == ArrSetupViewModel.instanceLimit(for: .sonarr)
        )
    }

    @Test("An existing untiered pair is split into HD and 4K by age")
    func migrationAssignsTiersToAnExistingPair() {
        // The tier was added after multi-instance already worked, so a user with
        // two Sonarr servers has two profiles that both default to HD. Left alone
        // they badge identically and collide in the merged row. The 4K instance is
        // the one added second, in every setup that grows this way.
        let older = ArrServiceProfile(displayName: "Sonarr", hostURL: "http://a", serviceType: .sonarr)
        let newer = ArrServiceProfile(displayName: "Sonarr 2", hostURL: "http://b", serviceType: .sonarr)
        newer.dateAdded = older.dateAdded.addingTimeInterval(60)
        #expect(older.qualityTier == .hd)
        #expect(newer.qualityTier == .hd)

        ArrServiceManager.normalizeQualityTiers(in: [newer, older])

        #expect(older.qualityTier == .hd)
        #expect(newer.qualityTier == .uhd)
    }

    @Test("A pair that already has a tier each is left alone")
    func migrationIsIdempotent() {
        let hd = ArrServiceProfile(displayName: "HD", hostURL: "http://a", serviceType: .radarr, qualityTier: .hd)
        let uhd = ArrServiceProfile(displayName: "4K", hostURL: "http://b", serviceType: .radarr, qualityTier: .uhd)
        uhd.dateAdded = hd.dateAdded.addingTimeInterval(-60)

        // Deliberately aged backwards: a correct assignment must survive a second
        // launch even when the 4K server happens to be the older profile.
        ArrServiceManager.normalizeQualityTiers(in: [hd, uhd])

        #expect(hd.qualityTier == .hd)
        #expect(uhd.qualityTier == .uhd)
    }

    // MARK: - Detail queue ownership

    /// The movie card must not borrow the HD server's queue row merely because
    /// it happens to use the same integer library ID as the 4K movie currently
    /// being viewed. This is the exact shape behind the live "The Invite" /
    /// "Mamma Mia!" failure: both were id 211, but only one was downloading.
    @Test("A movie detail queue matches the issuing server as well as the library ID")
    func movieDetailQueueKeepsCollidingIDsSeparate() throws {
        let hdID = UUID()
        let uhdID = UUID()
        let hd = ArrInstanceRef(id: hdID, serviceType: .radarr, displayName: "Radarr HD", tier: .hd)
        let uhd = ArrInstanceRef(id: uhdID, serviceType: .radarr, displayName: "Radarr 4K", tier: .uhd)

        let target = try #require(ArrLibraryEntry(copies: [
            Self.movie(id: 211, title: "The Invite", tmdbId: 1339713).stamped(with: uhdID)
        ]))
        let records = [
            ArrInstanced(try Self.queueItem(id: 1, movieID: 211, progress: 0.25), on: uhd),
            // A different HD movie has the same local library ID. It is deliberately
            // further along, so a bare-ID implementation would visibly prefer it.
            ArrInstanced(try Self.queueItem(id: 2, movieID: 211, progress: 0.90), on: hd)
        ]

        let items = arrDetailQueueItems(
            for: target,
            fallbackLibraryID: target.primary.id,
            queueRecords: records,
            libraryID: \.movieId
        )

        #expect(items.map(\.value.id) == [1])
        #expect(items.map(\.instance.id) == [uhdID])
    }

    /// The same server-and-ID address applies to Sonarr. This is intentionally a
    /// separate assertion rather than a generic-only test: a future call site can
    /// pass `movieId` for either type and still compile, while showing a wrong card.
    @Test("A series detail queue matches the issuing server as well as the library ID")
    func seriesDetailQueueKeepsCollidingIDsSeparate() throws {
        let hdID = UUID()
        let uhdID = UUID()
        let hd = ArrInstanceRef(id: hdID, serviceType: .sonarr, displayName: "Sonarr HD", tier: .hd)
        let uhd = ArrInstanceRef(id: uhdID, serviceType: .sonarr, displayName: "Sonarr 4K", tier: .uhd)

        let target = try #require(ArrLibraryEntry(copies: [
            Self.series(id: 211, title: "The Target Show", tvdbId: 7001).stamped(with: uhdID)
        ]))
        let records = [
            ArrInstanced(try Self.queueItem(id: 1, seriesID: 211, progress: 0.25), on: uhd),
            ArrInstanced(try Self.queueItem(id: 2, seriesID: 211, progress: 0.90), on: hd)
        ]

        let items = arrDetailQueueItems(
            for: target,
            fallbackLibraryID: target.primary.id,
            queueRecords: records,
            libraryID: \.seriesId
        )

        #expect(items.map(\.value.id) == [1])
        #expect(items.map(\.instance.id) == [uhdID])
    }

    @Test("A legacy detail fallback keeps the server address when the library is still resolving")
    func detailQueueFallbackUsesItsExplicitInstance() throws {
        let hdID = UUID()
        let uhdID = UUID()
        let hd = ArrInstanceRef(id: hdID, serviceType: .radarr, displayName: "Radarr HD", tier: .hd)
        let uhd = ArrInstanceRef(id: uhdID, serviceType: .radarr, displayName: "Radarr 4K", tier: .uhd)
        let records = [
            ArrInstanced(try Self.queueItem(id: 1, movieID: 211, progress: 0.90), on: hd),
            ArrInstanced(try Self.queueItem(id: 2, movieID: 211, progress: 0.25), on: uhd)
        ]

        let items = arrDetailQueueItems(
            for: Optional<ArrLibraryEntry<RadarrMovie>>.none,
            fallbackLibraryID: 211,
            fallbackInstanceID: uhdID,
            queueRecords: records,
            libraryID: \.movieId
        )

        #expect(items.map(\.value.id) == [2])
        #expect(items.map(\.instance.id) == [uhdID])
    }

    @Test("An unaddressed detail fallback refuses a colliding paired queue")
    func detailQueueFallbackFailsClosedForPairedInstances() throws {
        let hd = ArrInstanceRef(id: UUID(), serviceType: .sonarr, displayName: "Sonarr HD", tier: .hd)
        let uhd = ArrInstanceRef(id: UUID(), serviceType: .sonarr, displayName: "Sonarr 4K", tier: .uhd)
        let records = [
            ArrInstanced(try Self.queueItem(id: 1, seriesID: 211, progress: 0.90), on: hd),
            ArrInstanced(try Self.queueItem(id: 2, seriesID: 211, progress: 0.25), on: uhd)
        ]

        let items = arrDetailQueueItems(
            for: Optional<ArrLibraryEntry<SonarrSeries>>.none,
            fallbackLibraryID: 211,
            queueRecords: records,
            libraryID: \.seriesId
        )

        #expect(items.isEmpty)
    }

    @Test("Detail hero badges receive only their scoped queue rows")
    func detailHeroBadgesIgnoreOtherServerQueueCollisions() throws {
        let hdID = UUID()
        let uhdID = UUID()
        let hdRadarr = ArrInstanceRef(id: hdID, serviceType: .radarr, displayName: "Radarr HD", tier: .hd)
        let uhdRadarr = ArrInstanceRef(id: uhdID, serviceType: .radarr, displayName: "Radarr 4K", tier: .uhd)
        let targetMovie = try Self.movie(id: 211, title: "The Invite", tmdbId: 1339713).stamped(with: uhdID)
        let movieEntry = try #require(ArrLibraryEntry(copies: [targetMovie]))
        let movieRecords = [
            ArrInstanced(try Self.queueItem(id: 1, movieID: 211, progress: 0.5), on: hdRadarr),
            ArrInstanced(try Self.queueItem(id: 2, movieID: 999, progress: 0.5), on: uhdRadarr)
        ]
        let scopedMovieQueue = arrDetailQueueItems(
            for: movieEntry,
            fallbackLibraryID: targetMovie.id,
            queueRecords: movieRecords,
            libraryID: \.movieId
        )
        let movieBadges = targetMovie.detailBadges(context: ArrBadgeContext(
            queue: scopedMovieQueue.map(\.value),
            isInLibrary: true,
            hasBazarr: false
        ))
        #expect(movieBadges.contains { $0.label.contains("Downloading") } == false)

        let hdSonarr = ArrInstanceRef(id: hdID, serviceType: .sonarr, displayName: "Sonarr HD", tier: .hd)
        let uhdSonarr = ArrInstanceRef(id: uhdID, serviceType: .sonarr, displayName: "Sonarr 4K", tier: .uhd)
        let targetSeries = try Self.series(id: 211, title: "The Target Show", tvdbId: 7001).stamped(with: uhdID)
        let seriesEntry = try #require(ArrLibraryEntry(copies: [targetSeries]))
        let seriesRecords = [
            ArrInstanced(try Self.queueItem(id: 3, seriesID: 211, progress: 0.5), on: hdSonarr),
            ArrInstanced(try Self.queueItem(id: 4, seriesID: 999, progress: 0.5), on: uhdSonarr)
        ]
        let scopedSeriesQueue = arrDetailQueueItems(
            for: seriesEntry,
            fallbackLibraryID: targetSeries.id,
            queueRecords: seriesRecords,
            libraryID: \.seriesId
        )
        let seriesBadges = targetSeries.detailBadges(context: ArrBadgeContext(
            queue: scopedSeriesQueue.map(\.value),
            isInLibrary: true,
            hasBazarr: false
        ))
        #expect(seriesBadges.contains { $0.label.contains("Downloading") } == false)
    }

    @Test("Immediate Downloads handoff only accepts a real torrent hash")
    func immediateDownloadHandoffRequiresATorrent() throws {
        let torrent = try Self.queueItem(
            id: 1,
            movieID: 211,
            progress: 0.5,
            protocolName: "ToRrEnT",
            downloadID: "ABC123"
        )
        let usenet = try Self.queueItem(
            id: 2,
            movieID: 211,
            progress: 0.5,
            protocolName: "usenet",
            downloadID: "SAB-42"
        )
        let missingHash = try Self.queueItem(
            id: 3,
            movieID: 211,
            progress: 0.5,
            protocolName: "torrent"
        )

        #expect(arrDetailDownloadSelection(for: torrent) == .torrent(hash: "ABC123"))
        #expect(arrDetailDownloadSelection(for: usenet) == nil)
        #expect(arrDetailDownloadSelection(for: missingHash) == nil)
    }

    // MARK: - Fixtures

    private static func queueItem(
        id: Int,
        movieID: Int? = nil,
        seriesID: Int? = nil,
        progress: Double,
        protocolName: String? = nil,
        downloadID: String? = nil
    ) throws -> ArrQueueItem {
        let size = 1_000.0
        let sizeLeft = size * (1 - progress)
        let movie = movieID.map { "\"movieId\": \($0)" } ?? ""
        let series = seriesID.map { "\"seriesId\": \($0)" } ?? ""
        let protocolField = protocolName.map { "\"protocol\": \"\($0)\"" } ?? ""
        let download = downloadID.map { "\"downloadId\": \"\($0)\"" } ?? ""
        let fields = [
            "\"id\": \(id)",
            "\"status\": \"downloading\"",
            "\"size\": \(size)",
            "\"sizeleft\": \(sizeLeft)",
            movie,
            series,
            protocolField,
            download
        ].filter { !$0.isEmpty }.joined(separator: ",")
        return try JSONDecoder().decode(ArrQueueItem.self, from: Data("{\(fields)}".utf8))
    }

    /// Decoded rather than constructed, so every fixture goes through the real
    /// decoder - which is where `instanceID` has to start out nil.
    private static func movie(
        id: Int,
        title: String,
        tmdbId: Int? = nil,
        year: Int? = nil,
        hasFile: Bool? = nil
    ) throws -> RadarrMovie {
        var fields = ["\"id\": \(id)", "\"title\": \"\(title)\""]
        if let tmdbId { fields.append("\"tmdbId\": \(tmdbId)") }
        if let year { fields.append("\"year\": \(year)") }
        if let hasFile { fields.append("\"hasFile\": \(hasFile)") }
        return try JSONDecoder().decode(RadarrMovie.self, from: Data("{\(fields.joined(separator: ", "))}".utf8))
    }

    private static func series(id: Int, title: String, tvdbId: Int? = nil) throws -> SonarrSeries {
        var fields = ["\"id\": \(id)", "\"title\": \"\(title)\""]
        if let tvdbId { fields.append("\"tvdbId\": \(tvdbId)") }
        return try JSONDecoder().decode(SonarrSeries.self, from: Data("{\(fields.joined(separator: ", "))}".utf8))
    }
}

// MARK: - Two real servers

/// The manager and view-model half, driven against two loopback Radarr servers.
///
/// The unit tests above pin the merge and identity rules; these pin the thing that
/// actually breaks a user's library - which server a command is sent to. Both
/// servers here deliberately reuse the same library IDs for different films, which
/// is exactly what a real HD/4K pair does.
@Suite("Arr dual instance routing", .serialized)
@MainActor
struct ArrDualInstanceRoutingTests {

    @Test("The library is the union of both servers, each item knowing its server")
    func libraryIsTheUnionOfBothServers() async throws {
        let hd = try await DualInstanceRadarrServer(
            label: "hd",
            movies: #"[{"id":1,"title":"Dune","tmdbId":438631},{"id":2,"title":"Sinners","tmdbId":1233413}]"#
        )
        let uhd = try await DualInstanceRadarrServer(
            label: "4k",
            movies: #"[{"id":1,"title":"Dune","tmdbId":438631}]"#
        )
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, hdID, uhdID in
            let union = try await manager.loadMovieLibrary()

            #expect(union.count == 3)
            #expect(union.filter { $0.instanceID == hdID }.map(\.title).sorted() == ["Dune", "Sinners"])
            #expect(union.filter { $0.instanceID == uhdID }.map(\.title) == ["Dune"])

            // And the merged view the list actually renders.
            let entries = manager.mergedMovieLibrary
            #expect(entries.count == 2)
            let dune = try #require(entries.first { $0.primary.title == "Dune" })
            #expect(dune.isOnMultipleInstances)
            #expect(dune.instanceIDs == [hdID, uhdID])
        }
    }

    @Test("One server being down leaves the other's library on screen")
    func oneServerFailingYieldsAPartialLibrary() async throws {
        let hd = try await DualInstanceRadarrServer(
            label: "hd-partial",
            movies: #"[{"id":1,"title":"Dune","tmdbId":438631}]"#
        )
        let uhd = try await DualInstanceRadarrServer(label: "4k-partial", movies: "[]")
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, hdID, _ in
            // Kill the 4K server after both connected, the way one going offline
            // mid-session does. A broken 4K instance must not empty the HD library.
            uhd.stop()

            let union = try await manager.loadMovieLibrary()
            #expect(union.map(\.title) == ["Dune"])
            #expect(union.first?.instanceID == hdID)
        }
    }

    @Test("Deleting a merged row deletes it from both servers, at each server's own ID")
    func deletingAMergedRowHitsBothServers() async throws {
        // The IDs differ on purpose: sending the HD ID to the 4K server is the
        // exact bug this routes around, and it would silently delete a different
        // film rather than fail.
        let hd = try await DualInstanceRadarrServer(
            label: "hd-delete",
            movies: #"[{"id":11,"title":"Dune","tmdbId":438631}]"#
        )
        let uhd = try await DualInstanceRadarrServer(
            label: "4k-delete",
            movies: #"[{"id":77,"title":"Dune","tmdbId":438631}]"#
        )
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, _, _ in
            let viewModel = RadarrViewModel(serviceManager: manager)
            await viewModel.loadMovies()

            let entry = try #require(viewModel.filteredItems.first)
            #expect(entry.copies.count == 2)

            await viewModel.deleteEntries([entry], deleteFiles: false)

            #expect(hd.deletedPaths == ["/api/v3/movie/11"])
            #expect(uhd.deletedPaths == ["/api/v3/movie/77"])
            #expect(viewModel.movies.isEmpty)
        }
    }

    @Test("A search is dispatched to the server that owns the copy")
    func searchIsRoutedToTheOwningServer() async throws {
        let hd = try await DualInstanceRadarrServer(
            label: "hd-search",
            movies: #"[{"id":11,"title":"Dune","tmdbId":438631}]"#
        )
        let uhd = try await DualInstanceRadarrServer(
            label: "4k-search",
            movies: #"[{"id":77,"title":"Dune","tmdbId":438631}]"#
        )
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, _, uhdID in
            let viewModel = RadarrViewModel(serviceManager: manager)
            await viewModel.loadMovies()

            // "Search for the 4K copy" must reach the 4K server. Sent to the HD
            // server it would grab an HD release into the wrong library.
            _ = await viewModel.searchMovie(movieId: 77, instanceID: uhdID)

            #expect(uhd.commandBodies.count == 1)
            #expect(hd.commandBodies.isEmpty)
        }
    }

    @Test("An unknown explicit destination never falls back to the active server")
    func unknownDestinationFailsClosed() async throws {
        let hd = try await DualInstanceRadarrServer(label: "hd-fail-closed", movies: "[]")
        let uhd = try await DualInstanceRadarrServer(label: "4k-fail-closed", movies: "[]")
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, _, _ in
            let viewModel = RadarrViewModel(serviceManager: manager)
            let before = hd.requestedPaths

            let added = await viewModel.addMovie(
                title: "Dune",
                tmdbId: 438631,
                qualityProfileId: 1,
                rootFolderPath: "/movies",
                instanceID: UUID()
            )

            #expect(added == false)
            #expect(hd.requestedPaths == before)
        }
    }

    @Test("A hidden server remains an explicit command destination")
    func hiddenDestinationStillRoutesExplicitly() async throws {
        let hd = try await DualInstanceRadarrServer(label: "hd-hidden-route", movies: "[]")
        let uhd = try await DualInstanceRadarrServer(label: "4k-hidden-route", movies: "[]")
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, hdID, uhdID in
            manager.showOnlyInstance(hdID, serviceType: .radarr)
            let viewModel = RadarrViewModel(serviceManager: manager)

            let searched = await viewModel.searchMovie(movieId: 77, instanceID: uhdID)

            #expect(searched)
            #expect(hd.commandBodies.isEmpty)
            #expect(uhd.commandBodies.count == 1)
        }
    }

    /// Interactive-search results exist only in the server process that returned
    /// them. Posting their guid to the merely-active server produces Radarr's
    /// cache-miss error, even when the local movie ID happens to look valid there.
    @Test("Interactive search and release grab stay on the 4K Radarr that owns the copy")
    func interactiveReleaseSearchAndGrabStayOnOwningRadarr() async throws {
        let hd = try await DualInstanceRadarrServer(
            label: "hd-release-route",
            movies: #"[{"id":211,"title":"Mamma Mia!","tmdbId":11631}]"#,
            releaseResponseJSON: #"[{"guid":"hd-guid","indexerId":1,"title":"Wrong HD Release"}]"#
        )
        let uhd = try await DualInstanceRadarrServer(
            label: "4k-release-route",
            movies: #"[{"id":211,"title":"The Invite","tmdbId":1339713}]"#,
            releaseResponseJSON: #"[{"guid":"uhd-guid","indexerId":2,"title":"The Invite 2160p"}]"#
        )
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, _, uhdID in
            let viewModel = RadarrViewModel(serviceManager: manager)
            await viewModel.loadMovies()

            let releases = try await viewModel.interactiveSearchMovie(movieId: 211, instanceID: uhdID)
            let release = try #require(releases.first)
            #expect(release.title == "The Invite 2160p")
            #expect(uhd.requestedPaths.contains { $0.hasPrefix("/api/v3/release?") })
            #expect(hd.requestedPaths.contains { $0.hasPrefix("/api/v3/release?") } == false)

            #expect(await viewModel.grabRelease(release, instanceID: uhdID))
            #expect(uhd.releaseBodies.count == 1)
            #expect(uhd.releaseBodies.first?.contains("uhd-guid") == true)
            #expect(hd.releaseBodies.isEmpty)
        }
    }

    /// The release sheet spins until `grabRelease` returns, so it must return when
    /// the server accepts the grab. The queue reload afterwards is held open here:
    /// awaited inline, it kept the sheet up for as long as the slowest queue took.
    @Test("A grab answers once the server accepts it, without waiting on the queue reload", .timeLimit(.minutes(1)))
    func grabDoesNotWaitForQueueReload() async throws {
        let hd = try await DualInstanceRadarrServer(label: "hd-grab-fast", movies: "[]")
        let uhd = try await DualInstanceRadarrServer(
            label: "4k-grab-fast",
            movies: #"[{"id":211,"title":"The Invite","tmdbId":1339713}]"#,
            releaseResponseJSON: #"[{"guid":"uhd-guid","indexerId":2,"title":"The Invite 2160p"}]"#
        )
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, _, uhdID in
            let viewModel = RadarrViewModel(serviceManager: manager)
            await viewModel.loadMovies()
            let releases = try await viewModel.interactiveSearchMovie(movieId: 211, instanceID: uhdID)
            let release = try #require(releases.first)

            let (held, heldContinuation) = AsyncStream<Void>.makeStream()
            uhd.queueRequestHeld = { heldContinuation.yield() }
            hd.queueRequestHeld = { heldContinuation.yield() }
            uhd.holdsQueueRequests = true
            hd.holdsQueueRequests = true

            #expect(await viewModel.grabRelease(release, instanceID: uhdID))
            #expect(uhd.releaseBodies.count == 1)

            // The queue is still reloaded, just after the sheet has its answer.
            var iterator = held.makeAsyncIterator()
            _ = await iterator.next()
        }
    }

    @Test("A release with an unknown server is never grabbed by the active Radarr")
    func unknownReleaseServerFailsClosed() async throws {
        let hd = try await DualInstanceRadarrServer(label: "hd-release-fail-closed", movies: "[]")
        let uhd = try await DualInstanceRadarrServer(label: "4k-release-fail-closed", movies: "[]")
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, _, _ in
            let viewModel = RadarrViewModel(serviceManager: manager)
            let release = try #require(
                try JSONDecoder().decode([ArrRelease].self, from: Data(#"[{"guid":"orphan-guid","indexerId":9,"title":"Orphan release"}]"#.utf8)).first
            )

            #expect(await viewModel.grabRelease(release, instanceID: UUID()) == false)
            #expect(hd.releaseBodies.isEmpty)
            #expect(uhd.releaseBodies.isEmpty)
        }
    }

    /// Queue IDs are generated separately by each Radarr instance. Removing the
    /// 4K row therefore needs the same explicit route as a release grab; choosing
    /// the first id match would silently delete the HD download instead.
    @Test("A server-scoped queue removal never deletes a same-ID row on the other Radarr")
    func queueRemovalStaysOnOwningRadarr() async throws {
        let hd = try await DualInstanceRadarrServer(label: "hd-queue-remove", movies: "[]")
        let uhd = try await DualInstanceRadarrServer(label: "4k-queue-remove", movies: "[]")
        defer { hd.stop(); uhd.stop() }

        hd.queueBody = #"{"page":1,"pageSize":100,"totalRecords":1,"records":[{"id":9,"movieId":211,"title":"HD Collision","status":"downloading"}]}"#
        uhd.queueBody = #"{"page":1,"pageSize":100,"totalRecords":1,"records":[{"id":9,"movieId":211,"title":"4K Target","status":"downloading"}]}"#

        try await withPair(hd: hd, uhd: uhd) { manager, _, uhdID in
            let viewModel = RadarrViewModel(serviceManager: manager)
            await viewModel.loadQueue()

            #expect(await viewModel.removeQueueItem(id: 9, instanceID: uhdID))
            #expect(uhd.deletedPaths == ["/api/v3/queue/9"])
            #expect(hd.deletedPaths.isEmpty)
            #expect(viewModel.queueRecords.map(\.instance.id).count == 1)
            #expect(viewModel.queueRecords.first?.instance.id != uhdID)
        }
    }

    @Test("An import scan stays on the selected 4K server")
    func importScanUsesTheSelectedServer() async throws {
        let hd = try await DualInstanceRadarrServer(label: "hd-import", movies: "[]")
        let uhd = try await DualInstanceRadarrServer(label: "4k-import", movies: "[]")
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, _, uhdID in
            let viewModel = LibraryImportScanViewModel(
                path: "/imports/movies",
                service: .radarr,
                serviceManager: manager,
                instanceID: uhdID
            )
            viewModel.autoIdentifyEnabled = false

            await viewModel.loadFiles()

            #expect(viewModel.scanError == nil)
            #expect(hd.requestedPaths.filter { $0.hasPrefix("/api/v3/manualimport") }.isEmpty)
            #expect(uhd.requestedPaths.contains { $0.hasPrefix("/api/v3/manualimport") })
        }
    }

    @Test("Root folders remain scoped to their server")
    func rootFoldersAreScopedByInstance() async throws {
        let hd = try await DualInstanceRadarrServer(
            label: "hd-roots",
            movies: "[]",
            rootFolders: #"[{"id":1,"path":"/media/hd"}]"#
        )
        let uhd = try await DualInstanceRadarrServer(
            label: "4k-roots",
            movies: "[]",
            rootFolders: #"[{"id":2,"path":"/media/4k"}]"#
        )
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, hdID, uhdID in
            #expect(manager.rootFolders(for: hdID).map(\.path) == ["/media/hd"])
            #expect(manager.rootFolders(for: uhdID).map(\.path) == ["/media/4k"])
        }
    }

    @Test("Root folder browser state tracks selected instance")
    func rootFolderBrowserStateTracksSelection() {
        let browser = ArrRootFolderBrowserState()
        #expect(browser.selectedInstanceID == nil)
        let sampleID = UUID()
        browser.selectedInstanceID = sampleID
        #expect(browser.selectedInstanceID == sampleID)
    }

    @Test("Disk space browser state tracks selection and reconciles")
    func diskSpaceBrowserStateTracksSelectionAndReconciles() {
        let browser = ArrDiskSpaceBrowserState()
        #expect(browser.selectedDiskID == nil)
        let sample = ArrDiskSpaceSnapshot(
            serviceType: .sonarr,
            path: "/media",
            label: "Media",
            freeSpace: 500_000,
            totalSpace: 1_000_000
        )
        browser.snapshots = [sample]
        browser.reconcileSelection()
        #expect(browser.selectedDiskID == sample.id)

        browser.selectedDiskID = "missing-id"
        browser.reconcileSelection()
        #expect(browser.selectedDiskID == sample.id)
    }

    /// Two servers on one machine report the same mounts. The split view's list is
    /// keyed by snapshot id, so an id built from the path alone collapses an HD/4K
    /// pair into one row - and selecting it points the inspector at whichever server
    /// happened to answer first. This runs the real load against two loopback Radarrs
    /// serving the *same* mount path and asserts both rows survive it.
    @Test("Two servers reporting one mount stay two selectable drives")
    func diskSpaceSeparatesInstancesSharingAMountPoint() async throws {
        let hd = try await DualInstanceRadarrServer(
            label: "hd-disk",
            movies: "[]",
            diskSpace: #"[{"path":"/media","label":"Media","freeSpace":500000000000,"totalSpace":4000000000000}]"#
        )
        let uhd = try await DualInstanceRadarrServer(
            label: "4k-disk",
            movies: "[]",
            diskSpace: #"[{"path":"/media","label":"Media 4K","freeSpace":100000000000,"totalSpace":8000000000000}]"#
        )
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, hdID, uhdID in
            let browser = ArrDiskSpaceBrowserState()
            await browser.loadDiskSpace(serviceManager: manager)

            #expect(browser.snapshots.count == 2)
            #expect(Set(browser.snapshots.map(\.id)).count == 2)
            #expect(Set(browser.snapshots.compactMap(\.instance?.id)) == [hdID, uhdID])
            #expect(browser.snapshots.allSatisfy { $0.path == "/media" })

            // Nothing selected yet: the pane opens on a drive rather than empty.
            #expect(browser.selectedDiskID == browser.snapshots.first?.id)

            // A drive chosen on the 4K server is still that drive after a refresh.
            // Reconciliation compares ids, and both rows answer to "/media".
            let uhdDrive = try #require(browser.snapshots.first { $0.instance?.id == uhdID })
            browser.selectedDiskID = uhdDrive.id
            await browser.loadDiskSpace(serviceManager: manager)
            #expect(browser.selectedDiskID == uhdDrive.id)
            #expect(browser.snapshots.first { $0.id == uhdDrive.id }?.label == "Media 4K")

            // Filtering that server out leaves a selection naming a drive that is no
            // longer listed; the pane must move rather than go blank beside a list
            // that still has rows in it.
            manager.showOnlyInstance(hdID, serviceType: .radarr)
            await browser.loadDiskSpace(serviceManager: manager)
            #expect(browser.snapshots.count == 1)
            #expect(browser.selectedDiskID != uhdDrive.id)
            #expect(browser.selectedDiskID == browser.snapshots.first?.id)
        }
    }

    /// The mappings list blends every server's mappings into one column, so its order
    /// is the only thing telling a reader which server they are editing. Sorting is by
    /// service, then HD before 4K, then host - and host comparison is
    /// case-insensitive, because a mapping typed as "NAS" is the same machine as one
    /// typed "nas" and they belong next to each other.
    @Test("Remote path mappings sort by service, then tier, then host")
    func remotePathMappingsSortByServiceTierThenHost() {
        func ref(_ serviceType: ArrServiceType, _ tier: ArrQualityTier) -> ArrInstanceRef {
            ArrInstanceRef(
                id: UUID(),
                serviceType: serviceType,
                displayName: "\(serviceType.displayName) \(tier.label)",
                tier: tier
            )
        }

        func entry(
            _ serviceType: ArrServiceType,
            _ tier: ArrQualityTier,
            host: String,
            id: Int
        ) -> RemotePathMappingEntry {
            RemotePathMappingEntry(
                serviceType: serviceType,
                mapping: ArrRemotePathMapping(
                    id: id,
                    host: host,
                    remotePath: "/remote/\(host)",
                    localPath: "/local/\(host)"
                ),
                instance: ref(serviceType, tier)
            )
        }

        let browser = ArrRemotePathMappingBrowserState()
        browser.mappings = [
            entry(.sonarr, .uhd, host: "nas", id: 1),
            entry(.radarr, .hd, host: "seedbox", id: 2),
            entry(.sonarr, .hd, host: "NAS", id: 3),
            entry(.radarr, .uhd, host: "attic", id: 4),
            entry(.sonarr, .hd, host: "attic", id: 5)
        ]
        browser.sortMappings()

        #expect(
            browser.mappings.map { "\($0.serviceType.displayName)/\($0.instance?.shortLabel ?? "-")/\($0.mapping.host)" }
                == [
                    "Radarr/Default/seedbox",
                    "Radarr/4K/attic",
                    "Sonarr/Default/attic",
                    "Sonarr/Default/NAS",
                    "Sonarr/4K/nas"
                ]
        )
    }

    @Test("Badges appear only once a second server exists")
    func provenanceIsSuppressedForASingleServer() async throws {
        let hd = try await DualInstanceRadarrServer(label: "hd-badge", movies: "[]")
        let uhd = try await DualInstanceRadarrServer(label: "4k-badge", movies: "[]")
        defer { hd.stop(); uhd.stop() }

        let manager = ArrServiceManager()
        let hdProfile = ArrServiceProfile(displayName: "Radarr HD", hostURL: hd.baseURL, serviceType: .radarr, qualityTier: .hd)
        try await KeychainHelper.shared.save(key: hdProfile.apiKeyKeychainKey, value: "dual-key")
        defer { Task { try? await KeychainHelper.shared.delete(key: hdProfile.apiKeyKeychainKey) } }
        await manager.connectService(hdProfile)

        // One server: a badge saying "Radarr" on every row distinguishes nothing.
        #expect(manager.showsInstanceProvenance(for: .radarr) == false)

        let uhdProfile = ArrServiceProfile(displayName: "4K Radarr", hostURL: uhd.baseURL, serviceType: .radarr, qualityTier: .uhd)
        try await KeychainHelper.shared.save(key: uhdProfile.apiKeyKeychainKey, value: "dual-key")
        defer { Task { try? await KeychainHelper.shared.delete(key: uhdProfile.apiKeyKeychainKey) } }
        await manager.connectService(uhdProfile)

        #expect(manager.showsInstanceProvenance(for: .radarr))
        #expect(manager.radarrRefs.map(\.shortLabel) == ["Default", "4K"])
        #expect(manager.canAddInstance(of: .radarr) == false)
        #expect(manager.instanceSlotsRemaining(of: .radarr) == 0)
    }

    @Test("A hidden server drops out of the library without disconnecting")
    func filterNarrowsTheBlendedLibrary() async throws {
        let hd = try await DualInstanceRadarrServer(
            label: "hd-filter",
            movies: #"[{"id":1,"title":"Dune","tmdbId":438631}]"#
        )
        let uhd = try await DualInstanceRadarrServer(
            label: "4k-filter",
            movies: #"[{"id":1,"title":"Sinners","tmdbId":1233413}]"#
        )
        defer { hd.stop(); uhd.stop() }

        try await withPair(hd: hd, uhd: uhd) { manager, hdID, uhdID in
            #expect(try await manager.loadMovieLibrary().count == 2)

            manager.showOnlyInstance(hdID, serviceType: .radarr)
            let narrowed = try await manager.loadMovieLibrary()
            #expect(narrowed.map(\.title) == ["Dune"])
            // Hidden, not disconnected - the server is still there to come back to.
            #expect(manager.connectedRadarr.count == 2)
            #expect(manager.visibleRadarr.map(\.ref.id) == [hdID])

            manager.showAllInstances(of: .radarr)
            #expect(try await manager.loadMovieLibrary().count == 2)
            #expect(manager.visibleRadarr.map(\.ref.id) == [hdID, uhdID])
        }
    }

    /// Connects both servers as a Radarr pair, runs the body, and cleans up the
    /// Keychain entries and the persisted instance filter afterwards.
    private func withPair(
        hd: DualInstanceRadarrServer,
        uhd: DualInstanceRadarrServer,
        _ body: (ArrServiceManager, UUID, UUID) async throws -> Void
    ) async throws {
        let manager = ArrServiceManager()
        let hdProfile = ArrServiceProfile(displayName: "Radarr HD", hostURL: hd.baseURL, serviceType: .radarr, qualityTier: .hd)
        let uhdProfile = ArrServiceProfile(displayName: "4K Radarr", hostURL: uhd.baseURL, serviceType: .radarr, qualityTier: .uhd)

        for profile in [hdProfile, uhdProfile] {
            try await KeychainHelper.shared.save(key: profile.apiKeyKeychainKey, value: "dual-instance-key")
        }
        defer {
            let keys = [hdProfile.apiKeyKeychainKey, uhdProfile.apiKeyKeychainKey]
            Task {
                for key in keys { try? await KeychainHelper.shared.delete(key: key) }
            }
        }

        await manager.connectService(hdProfile)
        await manager.connectService(uhdProfile)
        #expect(manager.connectedRadarr.count == 2)

        try await body(manager, hdProfile.id, uhdProfile.id)

        // The filter persists to standard defaults; leave nothing behind.
        manager.showAllInstances(of: .radarr)
    }
}

/// A loopback Radarr that records the deletes and commands it is sent, so a test
/// can assert *which* server received an action rather than only that it succeeded.
/// Internal rather than file-private because `ArrQueuePollingObservationTests`
/// needs the same server: a connected Radarr answering `/api/v3/movie` and
/// `/api/v3/queue`. A third near-identical loopback fixture would be a copy whose
/// only distinguishing feature is which file it sits in.
final class DualInstanceRadarrServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue: DispatchQueue
    private let moviesBody: String
    private let rootFoldersBody: String
    private let diskSpaceBody: String
    private let downloadClientsBody: String
    private let releaseResponseJSON: String
    private let lock = NSLock()
    private var deletes: [String] = []
    private var commands: [String] = []
    private var releases: [String] = []
    private var puts: [(path: String, body: String)] = []
    private var requests: [String] = []

    /// Queue payload for `GET /api/v3/queue`, settable so one test can hand out
    /// identical data twice and another can change it between polls.
    var queueBody: String {
        get { lock.lock(); defer { lock.unlock() }; return _queueBody }
        set { lock.lock(); _queueBody = newValue; lock.unlock() }
    }
    private var _queueBody = #"{"page":1,"pageSize":100,"totalRecords":0,"records":[]}"#

    /// While set, `GET /api/v3/queue` is received but never answered, so a test can
    /// act on a refresh that is provably in flight. `queueRequestHeld` fires once per
    /// held request; `stop()` drops the held connections.
    var holdsQueueRequests: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _holdsQueueRequests }
        set { lock.lock(); _holdsQueueRequests = newValue; lock.unlock() }
    }
    private var _holdsQueueRequests = false
    nonisolated(unsafe) var queueRequestHeld: (@Sendable () -> Void)?

    init(
        label: String,
        movies: String,
        rootFolders: String = "[]",
        diskSpace: String = "[]",
        downloadClients: String = "[]",
        releaseResponseJSON: String = "[]"
    ) async throws {
        self.queue = DispatchQueue(label: "DualInstanceRadarrServer.\(label)")
        self.listener = try NWListener(using: .tcp, on: .any)
        self.moviesBody = movies
        self.rootFoldersBody = rootFolders
        self.diskSpaceBody = diskSpace
        self.downloadClientsBody = downloadClients
        self.releaseResponseJSON = releaseResponseJSON
        listener.newConnectionHandler = { [weak self] connection in
            self?.respond(to: connection)
        }
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.resume()
                case .failed(let error): continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    var baseURL: String {
        guard let port = listener.port else { fatalError("Dual-instance test server did not bind a port.") }
        return "http://127.0.0.1:\(port.rawValue)"
    }

    var deletedPaths: [String] {
        lock.lock(); defer { lock.unlock() }
        return deletes
    }

    var commandBodies: [String] {
        lock.lock(); defer { lock.unlock() }
        return commands
    }

    /// Bodies sent to Radarr's grab endpoint. The command list above cannot stand
    /// in for these: a release grab is a separate endpoint and its guid belongs to
    /// the server-local interactive-search cache.
    var releaseBodies: [String] {
        lock.lock(); defer { lock.unlock() }
        return releases
    }

    var requestedPaths: [String] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    /// Paths and bodies of every PUT, so a test can assert what a repair actually
    /// wrote rather than only that something was saved.
    var putRequests: [(path: String, body: String)] {
        lock.lock(); defer { lock.unlock() }
        return puts
    }

    func stop() { listener.cancel() }

    private func respond(to connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    /// URLSession is allowed to split the request head and JSON payload over
    /// separate TCP frames. Collect through the declared content length so route
    /// tests prove the actual release guid, rather than merely that a POST happened.
    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            guard let request = Self.parse(accumulated) else {
                if isComplete { connection.cancel() }
                else { self.receive(on: connection, buffer: accumulated) }
                return
            }

            self.lock.lock()
            self.requests.append(request.rawPath)
            if request.method == "DELETE" { self.deletes.append(request.path) }
            if request.method == "POST", request.path == "/api/v3/command" {
                self.commands.append(request.body)
            }
            if request.method == "POST", request.path == "/api/v3/release" {
                self.releases.append(request.body)
            }
            if request.method == "PUT" { self.puts.append((request.path, request.body)) }
            self.lock.unlock()

            if request.method == "GET", request.path == "/api/v3/queue", self.holdsQueueRequests {
                self.queueRequestHeld?()
                return
            }

            let body: String
            switch (request.method, request.path) {
            case ("GET", "/api/v3/movie"): body = self.moviesBody
            case ("GET", "/api/v3/rootfolder"): body = self.rootFoldersBody
            case ("GET", "/api/v3/diskspace"): body = self.diskSpaceBody
            case ("GET", "/api/v3/downloadclient"): body = self.downloadClientsBody
            // Arr answers a PUT with the saved row. Echoing the request body back is
            // the honest form of that: a test asserting on what was written reads the
            // recorded body, not this reply.
            case ("PUT", _): body = request.body
            case ("GET", "/api/v3/queue"): body = self.queueBody
            case ("GET", "/api/v3/release"): body = self.releaseResponseJSON
            // `ArrServiceManager.fetchQueueSnapshot` awaits queue and history
            // together, so an undecodable history throws the whole snapshot away
            // and the queue silently arrives empty. The default "[]" is not a page.
            case ("GET", "/api/v3/history"):
                body = #"{"page":1,"pageSize":100,"totalRecords":0,"records":[]}"#
            case ("GET", "/api/v3/system/status"): body = "{}"
            case ("POST", "/api/v3/command"): body = #"{"id":1,"name":"MoviesSearch"}"#
            case ("POST", "/api/v3/release"): body = "{}"
            case ("DELETE", _): body = "{}"
            default: body = "[]"
            }
            connection.send(
                content: Self.httpResponse(body: body),
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { _ in connection.cancel() }
            )
        }
    }

    private static func parse(_ buffer: Data) -> (method: String, rawPath: String, path: String, body: String)? {
        guard let separator = buffer.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: buffer[buffer.startIndex..<separator.lowerBound], encoding: .utf8) else {
            return nil
        }
        var lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        lines.removeFirst()
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let contentLength = lines.compactMap { line -> Int? in
            guard let colon = line.firstIndex(of: ":"),
                  String(line[..<colon]).caseInsensitiveCompare("Content-Length") == .orderedSame else { return nil }
            return Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }.first ?? 0
        let bodyBytes = Data(buffer[separator.upperBound...])
        guard bodyBytes.count >= contentLength else { return nil }

        let rawPath = String(parts[1])
        return (
            String(parts[0]),
            rawPath,
            String(rawPath.split(separator: "?", maxSplits: 1).first ?? ""),
            String(data: bodyBytes.prefix(contentLength), encoding: .utf8) ?? ""
        )
    }

    private static func httpResponse(body: String) -> Data {
        let bytes = Data(body.utf8)
        return Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\n\r\n".utf8) + bytes
    }
}
