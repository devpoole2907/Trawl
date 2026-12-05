import Foundation
import Testing
@testable import Trawl

/// The rules behind the December 2026 detail-view trim: what the stats card keeps,
/// what a film you don't have is called, and when Release Dates leads a film's page.
/// Each test names the screen it keeps honest.
@Suite("Arr detail trim")
@MainActor
struct ArrDetailTrimTests {
    /// Saturday 5 December 2026, 12:00 UTC.
    private static let now = Date(timeIntervalSince1970: 1_796_472_000)

    private static let hd = ArrInstanceRef(id: UUID(), serviceType: .radarr, displayName: "Radarr", tier: .hd)
    private static let uhd = ArrInstanceRef(id: UUID(), serviceType: .radarr, displayName: "Radarr 4K", tier: .uhd)

    private static func movie(
        hasFile: Bool = false,
        status: String = "released",
        inCinemas: String? = nil,
        digitalRelease: String? = nil,
        physicalRelease: String? = nil
    ) throws -> RadarrMovie {
        var json: [String: Any] = ["id": 1, "title": "The Matrix", "hasFile": hasFile, "status": status]
        if let inCinemas { json["inCinemas"] = inCinemas }
        if let digitalRelease { json["digitalRelease"] = digitalRelease }
        if let physicalRelease { json["physicalRelease"] = physicalRelease }
        return try JSONDecoder().decode(RadarrMovie.self, from: JSONSerialization.data(withJSONObject: json))
    }

    // MARK: - Stats card

    @Test("A pair shows each server's size, with a dash for the one that has nothing")
    func pairSizes() {
        let cells = ArrDiskSizeCell.cells(refs: [Self.hd, Self.uhd], copies: [Int64(94_268_211), 0]) { $0 }
        #expect(cells.map(\.label) == ["Default on Disk", "4K on Disk"])
        #expect(cells[0].value == ByteFormatter.format(bytes: 94_268_211))
        #expect(cells[1].value == "-")
    }

    @Test("One server shows one On Disk cell")
    func singleServerSize() {
        let cells = ArrDiskSizeCell.cells(refs: [], copies: [Int64(576_910_131)]) { $0 }
        #expect(cells == [ArrDiskSizeCell(value: ByteFormatter.format(bytes: 576_910_131), label: "On Disk")])
    }

    @Test("Nothing on disk anywhere hides the card", arguments: [[Int64?]]([[], [nil], [0], [nil, 0]]))
    func emptyHidesTheCard(sizes: [Int64?]) {
        let refs = sizes.count == 2 ? [Self.hd, Self.uhd] : []
        #expect(ArrDiskSizeCell.cells(refs: refs, copies: sizes) { $0 }.isEmpty)
    }

    @Test("Refs that don't line up with the copies fall back to one unlabelled cell")
    func mismatchedRefsDoNotMislabel() {
        // A partially loaded pair hands back one ref for two copies. Labelling by
        // position would call the 4K copy's size "Default".
        let cells = ArrDiskSizeCell.cells(refs: [Self.hd], copies: [Int64(10), 20]) { $0 }
        #expect(cells.map(\.label) == ["On Disk"])
    }

    // MARK: - A film you don't have

    @Test("A released film with no file is Missing; one you have is Downloaded")
    func missingNotReleased() throws {
        #expect(try Self.movie().displayStatus == "Missing")
        #expect(try Self.movie(hasFile: true).displayStatus == "Downloaded")
        #expect(try Self.movie(status: "inCinemas").displayStatus == "In Cinemas")
        #expect(try Self.movie(status: "announced").displayStatus == "Announced")
    }

    @Test("The Missing list keeps the release stage, since every row there is missing")
    func releaseStageForMissingLists() throws {
        #expect(try Self.movie().releaseStatusLabel == "Released")
        #expect(try Self.movie(status: "inCinemas").releaseStatusLabel == "In Cinemas")
    }

    @Test("The header chip says Missing with the warning glyph")
    func heroChip() throws {
        let badges = try Self.movie().detailBadges(context: ArrBadgeContext(queue: [], isInLibrary: true, hasBazarr: false))
        let status = try #require(badges.first)
        #expect(status.label == "Missing")
        #expect(status.icon == "exclamationmark.triangle.fill")

        let upcoming = try Self.movie(status: "announced").detailBadges(context: ArrBadgeContext(queue: [], isInLibrary: true, hasBazarr: false))
        #expect(upcoming.first?.icon == "clock")
    }

    // MARK: - Release Dates

    @Test("Release Dates leads while a date is still to come")
    func upcomingDateLeads() throws {
        let film = try Self.movie(status: "inCinemas", inCinemas: "2026-11-20T00:00:00Z", digitalRelease: "2027-01-14T00:00:00Z")
        #expect(film.hasTimelyReleaseDate(now: Self.now))
    }

    @Test("Release Dates leads for a month after the last date passes")
    func recentDateLeads() throws {
        #expect(try Self.movie(digitalRelease: "2026-11-20T00:00:00Z").hasTimelyReleaseDate(now: Self.now))
        #expect(try !Self.movie(digitalRelease: "2026-10-20T00:00:00Z").hasTimelyReleaseDate(now: Self.now))
    }

    @Test("A film whose dates are all history keeps Release Dates down by Details")
    func oldDatesMoveDown() throws {
        // The Matrix: 1999 cinemas, 2001 digital.
        let matrix = try Self.movie(inCinemas: "1999-03-30T00:00:00Z", digitalRelease: "2001-03-19T00:00:00Z", physicalRelease: "1999-11-25T00:00:00Z")
        #expect(!matrix.hasTimelyReleaseDate(now: Self.now))
        #expect(try !Self.movie().hasTimelyReleaseDate(now: Self.now), "No dates at all is not timely")
    }

    @Test("A bare calendar day parses as well as a timestamp")
    func calendarDayOnly() throws {
        #expect(try Self.movie(physicalRelease: "2026-12-25").hasTimelyReleaseDate(now: Self.now))
    }
}
