//
//  JellyfinWatchActivity.swift
//  Trawl
//
//  What each viewer on the Jellyfin server is watching, for Library's Watching row.
//

import Foundation

/// An episode or film as Jellyfin's resume and played lists return it, with the
/// viewer's own progress on it.
nonisolated struct JellyfinWatchItem: Decodable, Sendable, Equatable {
    let id: String
    let name: String?
    let type: String?
    let seriesId: String?
    let seriesName: String?
    let indexNumber: Int?
    let parentIndexNumber: Int?
    let productionYear: Int?
    let providerIds: [String: String]?
    let userData: UserData?

    nonisolated struct UserData: Decodable, Sendable, Equatable {
        let playedPercentage: Double?
        let played: Bool?
        let lastPlayedDate: String?

        enum CodingKeys: String, CodingKey {
            case playedPercentage = "PlayedPercentage"
            case played = "Played"
            case lastPlayedDate = "LastPlayedDate"
        }
    }

    var isEpisode: Bool { type == "Episode" }
    var isMovie: Bool { type == "Movie" }
    var lastPlayed: Date? { JellyfinWatchDate.parse(userData?.lastPlayedDate) }

    /// A provider ID by name, ignoring case: Jellyfin writes "Tvdb", plugins have
    /// written "TVDB".
    func providerID(_ key: String) -> String? {
        guard let providerIds else { return nil }
        let value = providerIds[key]
            ?? providerIds.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case type = "Type"
        case seriesId = "SeriesId"
        case seriesName = "SeriesName"
        case indexNumber = "IndexNumber"
        case parentIndexNumber = "ParentIndexNumber"
        case productionYear = "ProductionYear"
        case providerIds = "ProviderIds"
        case userData = "UserData"
    }
}

nonisolated struct JellyfinWatchItemsResponse: Decodable, Sendable {
    let items: [JellyfinWatchItem]

    enum CodingKeys: String, CodingKey {
        case items = "Items"
    }
}

/// One viewer and everything they have recently watched or are partway through.
nonisolated struct JellyfinViewerActivity: Sendable, Equatable {
    let viewer: String
    let items: [JellyfinWatchItem]
}

/// Every viewer's recent watching, and the provider IDs of the series their
/// episodes belong to.
nonisolated struct JellyfinWatchActivity: Sendable, Equatable {
    let viewers: [JellyfinViewerActivity]
    /// Keyed by Jellyfin series ID.
    let seriesProviderIDs: [String: [String: String]]
    let loadedAt: Date

    /// Two requests per viewer and one for the series, run together. A viewer
    /// whose history fails to load is left out rather than failing the row.
    static func load(using client: JellyfinAPIClient, now: Date = .now) async throws -> JellyfinWatchActivity {
        let users = try await client.getUsers().filter { !$0.isDisabled }

        let viewers = await withTaskGroup(of: (Int, JellyfinViewerActivity?).self) { group in
            for (index, user) in users.enumerated() {
                group.addTask {
                    async let resume = client.getResumeItems(userId: user.id)
                    async let played = client.getRecentlyPlayedItems(userId: user.id)
                    guard let resume = try? await resume, let played = try? await played else {
                        return (index, nil)
                    }
                    return (index, JellyfinViewerActivity(
                        viewer: user.name,
                        items: JellyfinWatchActivity.merged(resume + played)
                    ))
                }
            }
            var results: [(Int, JellyfinViewerActivity)] = []
            for await (index, activity) in group {
                if let activity { results.append((index, activity)) }
            }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }

        let seriesIDs = Set(viewers.flatMap { $0.items }.compactMap { $0.seriesId }).sorted()
        var providers: [String: [String: String]] = [:]
        if let series = try? await client.getItemsByID(seriesIDs) {
            for item in series {
                providers[item.id] = item.providerIds ?? [:]
            }
        }
        return JellyfinWatchActivity(viewers: viewers, seriesProviderIDs: providers, loadedAt: now)
    }

    /// One entry per item. An episode can be in both lists - finished once and
    /// being rewatched - and the later play is the one that says where they are.
    static func merged(_ items: [JellyfinWatchItem]) -> [JellyfinWatchItem] {
        var byID: [String: JellyfinWatchItem] = [:]
        var order: [String] = []
        for item in items {
            if let existing = byID[item.id] {
                if (item.lastPlayed ?? .distantPast) > (existing.lastPlayed ?? .distantPast) {
                    byID[item.id] = item
                }
            } else {
                byID[item.id] = item
                order.append(item.id)
            }
        }
        return order.compactMap { byID[$0] }
    }
}

/// Jellyfin writes seven fractional digits ("2026-12-04T02:42:57.8798633Z"),
/// which `ISO8601DateFormatter` refuses, so the fraction is cut to milliseconds.
nonisolated enum JellyfinWatchDate {
    static func parse(_ string: String?) -> Date? {
        guard var string, !string.isEmpty else { return nil }
        if let dot = string.firstIndex(of: ".") {
            let fractionEnd = string[dot...].dropFirst().firstIndex { !$0.isNumber } ?? string.endIndex
            let digits = string[string.index(after: dot)..<fractionEnd].prefix(3)
            string = String(string[..<dot]) + (digits.isEmpty ? "" : "." + digits) + String(string[fractionEnd...])
        }
        return fractional.date(from: string) ?? plain.date(from: string)
    }

    // Made once: the row parses every viewer's dates on each pass.
    nonisolated(unsafe) private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    nonisolated(unsafe) private static let plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
