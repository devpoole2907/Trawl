import Foundation
import Observation
import SwiftData
import SwiftUI

// MARK: - Instance Entry Types

struct ArrClientEntry<Client: SharedArrClient>: Identifiable {
    let id: UUID
    let displayName: String
    var client: Client?
    var isConnected: Bool = false
    var isConnecting: Bool = false
    var connectionError: String?
    var qualityProfiles: [ArrQualityProfile] = []
    var rootFolders: [ArrRootFolder] = []
    var tags: [ArrTag] = []
    /// Changes whenever a connection replaces this entry's client. Views use it
    /// to discard screen state that belongs to the previous server.
    var clientRevision = UUID()

    init(id: UUID, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

typealias SonarrClientEntry = ArrClientEntry<SonarrAPIClient>
typealias RadarrClientEntry = ArrClientEntry<RadarrAPIClient>

struct BazarrClientEntry: Identifiable {
    let id: UUID
    let displayName: String
    var client: BazarrAPIClient?
    var isConnected: Bool = false
    var isConnecting: Bool = false
    var connectionError: String?
    var languageProfiles: [BazarrLanguageProfile] = []
    var languages: [BazarrLanguage] = []
    var cachedSeries: [BazarrSeries] = []
    var cachedMovies: [BazarrMovie] = []

    init(id: UUID, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

enum ArrNotificationSetupStatus: Sendable {
    case notAdded
    case needsUpdate
    case configured
}

// MARK: - Service Manager

/// Central coordinator for all configured *arr services.
/// Holds active API clients and provides unified access to Sonarr/Radarr data.
@MainActor
@Observable
final class ArrServiceManager {

    // MARK: - Sonarr (multi-instance)
    private(set) var sonarrInstances: [SonarrClientEntry] = [] {
        didSet { instancesRevision &+= 1 }
    }
    private(set) var activeSonarrProfileID: UUID?

    // MARK: - Radarr (multi-instance)
    private(set) var radarrInstances: [RadarrClientEntry] = [] {
        didSet { instancesRevision &+= 1 }
    }
    private(set) var activeRadarrProfileID: UUID?

    // MARK: - Prowlarr (single instance)
    private(set) var prowlarrClient: ProwlarrAPIClient?
    private(set) var activeProwlarrProfileID: UUID?
    private(set) var prowlarrConnected: Bool = false
    private(set) var prowlarrIsConnecting: Bool = false
    private(set) var prowlarrConnectionError: String?
    private(set) var prowlarrTags: [ArrTag] = []

    // MARK: - Bazarr (multi-instance)
    private(set) var bazarrInstances: [BazarrClientEntry] = [] {
        didSet { instancesRevision &+= 1 }
    }
    private(set) var activeBazarrProfileID: UUID?

    // MARK: - Global state
    var lastLibraryImportTimestamp: Date = .distantPast
    private(set) var isInitializing: Bool = false
    private(set) var connectionErrors: [String: String] = [:]
    private(set) var storedProfiles: [ArrServiceProfile] = [] {
        didSet { instancesRevision &+= 1 }
    }

    /// Which instances the blended library is currently showing. Restored from
    /// preferences at init so a narrowed filter survives a launch; no UI exposes
    /// it yet, so in practice it starts and stays unfiltered.
    var instanceFilter: ArrInstanceFilterState = .load(from: .standard)

    // MARK: - Cached health & blocklist (populated eagerly so nav subtitles are ready)
    // Every cached collection below is fanned out across both instances of its
    // service and tagged with the server it came from. The tag is what lets a
    // unified list say which server raised a health check or blocked a release,
    // and what lets a delete reach the server that actually holds the row.
    private(set) var sonarrHealthChecks: [ArrInstanced<ArrHealthCheck>] = []
    private(set) var radarrHealthChecks: [ArrInstanced<ArrHealthCheck>] = []
    private(set) var prowlarrHealthChecks: [ArrInstanced<ArrHealthCheck>] = []
    private(set) var sonarrBlocklist: [ArrInstanced<ArrBlocklistItem>] = []
    private(set) var radarrBlocklist: [ArrInstanced<ArrBlocklistItem>] = []
    private(set) var sonarrImportListExclusions: [ArrInstanced<ArrImportListExclusion>] = []
    private(set) var radarrImportListExclusions: [ArrInstanced<ArrImportListExclusion>] = []
    private(set) var isLoadingHealth = false
    private(set) var isLoadingBlocklist = false
    private(set) var isLoadingImportListExclusions = false
    private(set) var blocklistError: String?
    private(set) var importListExclusionsError: String?

    // MARK: - Cached download queue & history
    // Owned here rather than by DownloadsViewModel so the tab-bar accessory can see
    // Arr download failures without standing up a second poller against Sonarr/Radarr.
    private(set) var sonarrQueue: [ArrInstanced<ArrQueueItem>] = [] {
        didSet { queueRevision &+= 1 }
    }
    private(set) var radarrQueue: [ArrInstanced<ArrQueueItem>] = [] {
        didSet { queueRevision &+= 1 }
    }
    private(set) var sonarrHistory: [ArrInstanced<ArrHistoryRecord>] = [] {
        didSet { queueRevision &+= 1 }
    }
    private(set) var radarrHistory: [ArrInstanced<ArrHistoryRecord>] = [] {
        didSet { queueRevision &+= 1 }
    }
    /// Observed, and deliberately only ever true during the *first* refresh - the
    /// only time a view shows a spinner for it. It used to flip on every poll,
    /// which meant two observer notifications every 5 seconds whether or not
    /// anything had changed.
    private(set) var isLoadingQueue = false
    /// Reentrancy guard, kept out of observation: it says a refresh is in flight,
    /// which is bookkeeping no view renders. Sharing one flag for both jobs is why
    /// the observed one had to keep flipping.
    @ObservationIgnored private var isRefreshingQueues = false
    /// True once a queue refresh has completed, successfully or not. Views use this to
    /// show a spinner on first load only.
    private(set) var hasLoadedQueueOnce = false
    private(set) var queueError: String?
    /// Bumped only when a poll actually brought new queue or history data.
    ///
    /// Exists so a view can memoise work derived from the queue without inventing
    /// its own "did this change" test: reading this is O(1), reading it keeps the
    /// view subscribed, and it moves if and only if one of the arrays above did.
    /// A cache keyed on it therefore cannot go stale - the same guarantee the
    /// guarded assignments give, expressed as a value a consumer can hold on to.
    private(set) var queueRevision: Int = 0

    /// Moves whenever the configured servers change: added, removed, reconnected,
    /// renamed, or re-tiered.
    ///
    /// `refs(for:)` is on the hot path of practically every list in the app - each
    /// library row asks for badges, each history row asked whether provenance is
    /// worth showing - and it rebuilt a `Dictionary` from `storedProfiles` on every
    /// call. Profiling a Release build on device put `refs(from:serviceType:)` at
    /// 110ms of a 28-second scroll purely from that. Servers change a handful of
    /// times in a session, so the answer is cacheable; this is the key that says
    /// when to throw the cache away.
    private(set) var instancesRevision: Int = 0
    /// Built refs per service, thrown away whole whenever `instancesRevision` moves.
    // Internal, not fileprivate: `refs(from:serviceType:)` lives in the
    // +Instances extension in another file.
    @ObservationIgnored var refsCache: [ArrServiceType: [ArrInstanceRef]] = [:]
    @ObservationIgnored var refsCacheRevision: Int = -1

    /// Cadence while a queue-facing view is on screen. Sonarr and Radarr each return
    /// 100 queue plus 100 history records per poll, so this sits a little slower than
    /// SyncService (2s) and SABnzbd (4s).
    var fastQueuePollingInterval: TimeInterval = 5.0
    /// App-wide cadence. Keeps the notification sheet's download issues current
    /// before the sheet is opened, so it stays cheap.
    var slowQueuePollingInterval: TimeInterval = 60.0
    private var queuePollingTask: Task<Void, Never>?
    /// How many views currently want the fast cadence.
    private var fastQueuePollingRequests = 0

    // MARK: - Automatic searches
    // A search sent from a movie or season screen, and the check afterwards for a
    // result landing in the queue. Held here, not in the screen: leaving and coming
    // back used to forget a search that was still running and offer it again.
    private(set) var automaticSearches: [ArrAutomaticSearchScope: ArrAutomaticSearchPhase] = [:]
    @ObservationIgnored private var automaticSearchTasks: [ArrAutomaticSearchScope: Task<Void, Never>] = [:]
    /// How often, and how many times, the queue is checked after a search.
    @ObservationIgnored var automaticSearchCheckInterval: Duration = .seconds(3)
    @ObservationIgnored var automaticSearchChecks = 6

    // MARK: - Backup work
    // Creating or uploading a backup takes long enough to leave Backups while it
    // runs. The flags live here so coming back still shows the work instead of
    // offering Create again.
    private(set) var backupWork: [UUID: ArrBackupWork] = [:]
    /// Bumped when a create or upload finishes, so an open Backups list reloads.
    private(set) var backupRevision = 0
    /// The server writes the archive after the command returns; the list reloads
    /// after this.
    @ObservationIgnored var backupSettleDelay: Duration = .seconds(3)

    // MARK: - Shared library caches
    // The Series/Movies tabs, Search, and Seerr's cast-credit navigation all read
    // the same two libraries. Owning them here means one fetch per instance rather
    // than one per view model, and no drift between what each surface believes is
    // in the library.
    @ObservationIgnored let seriesLibrary = ArrLibraryCache<SonarrSeries>()
    @ObservationIgnored let movieLibrary = ArrLibraryCache<RadarrMovie>()

    // MARK: - Persistent ViewModels
    public private(set) var calendarViewModel: ArrCalendarViewModel!

    init() {
        self.calendarViewModel = ArrCalendarViewModel(serviceManager: self)
    }

    // MARK: - Active entry helpers

    var activeSonarrEntry: SonarrClientEntry? {
        if let id = activeSonarrProfileID, let entry = sonarrInstances.first(where: { $0.id == id }) {
            return entry
        }
        return sonarrInstances.first { $0.isConnected } ?? sonarrInstances.first
    }

    var activeRadarrEntry: RadarrClientEntry? {
        if let id = activeRadarrProfileID, let entry = radarrInstances.first(where: { $0.id == id }) {
            return entry
        }
        return radarrInstances.first { $0.isConnected } ?? radarrInstances.first
    }

    var hasProwlarrInstance: Bool { storedProfiles.contains { $0.resolvedServiceType == .prowlarr && $0.isEnabled } }
    var hasSonarrInstance: Bool { !sonarrInstances.isEmpty }
    var hasRadarrInstance: Bool { !radarrInstances.isEmpty }
    var hasAnyConnectedSonarrInstance: Bool { sonarrInstances.contains { $0.isConnected } }
    var hasAnyConnectedRadarrInstance: Bool { radarrInstances.contains { $0.isConnected } }
    var hasAnyConnectedProwlarrInstance: Bool { prowlarrConnected }

    var hasBazarrInstance: Bool { !bazarrInstances.isEmpty }
    var hasAnyConnectedBazarrInstance: Bool { bazarrInstances.contains { $0.isConnected } }
    var bazarrConnectionError: String? {
        activeBazarrEntry?.connectionError ?? bazarrInstances.first?.connectionError
    }

    func sonarrClient(for profileID: UUID) -> SonarrAPIClient? {
        sonarrInstances.first(where: { $0.id == profileID && $0.isConnected })?.client
    }

    func radarrClient(for profileID: UUID) -> RadarrAPIClient? {
        radarrInstances.first(where: { $0.id == profileID && $0.isConnected })?.client
    }

    func bazarrClient(for profileID: UUID) -> BazarrAPIClient? {
        bazarrInstances.first(where: { $0.id == profileID })?.client
    }

    func iCalFeedLinks() async throws -> [ArrICalFeedLink] {
        var links: [ArrICalFeedLink] = []

        if let entry = activeSonarrEntry, entry.isConnected, let client = entry.client {
            let url = try await client.iCalFeedURL()
            links.append(try ArrICalFeedLink(
                serviceType: .sonarr,
                profileID: entry.id,
                displayName: entry.displayName,
                url: url,
                webcalURL: client.webcalURL(from: url)
            ))
        }

        if let entry = activeRadarrEntry, entry.isConnected, let client = entry.client {
            let url = try await client.iCalFeedURL()
            links.append(try ArrICalFeedLink(
                serviceType: .radarr,
                profileID: entry.id,
                displayName: entry.displayName,
                url: url,
                webcalURL: client.webcalURL(from: url)
            ))
        }

        if links.isEmpty {
            throw ArrError.noServiceConfigured
        }

        return links
    }

    /// The feed for one specific server.
    ///
    /// A calendar feed is a URL on a single server, so with an HD/4K pair there are
    /// two of them and the by-service call below can only ever hand back the active
    /// one - the other server's airings simply could not be subscribed to.
    func iCalFeedLink(for ref: ArrInstanceRef) async throws -> ArrICalFeedLink {
        let url: URL
        let webcal: URL
        switch ref.serviceType {
        case .sonarr:
            guard let client = sonarrClient(for: ref.id) else { throw ArrError.noServiceConfigured }
            url = try await client.iCalFeedURL()
            webcal = try client.webcalURL(from: url)
        case .radarr:
            guard let client = radarrClient(for: ref.id) else { throw ArrError.noServiceConfigured }
            url = try await client.iCalFeedURL()
            webcal = try client.webcalURL(from: url)
        case .prowlarr, .bazarr:
            throw ArrError.noServiceConfigured
        }
        return try ArrICalFeedLink(
            serviceType: ref.serviceType,
            profileID: ref.id,
            displayName: scopeLabel(for: ref),
            url: url,
            webcalURL: webcal
        )
    }

    func iCalFeedLink(for serviceType: ArrServiceType) async throws -> ArrICalFeedLink {
        switch serviceType {
        case .sonarr:
            guard let entry = activeSonarrEntry, entry.isConnected, let client = entry.client else {
                throw ArrError.noServiceConfigured
            }
            let url = try await client.iCalFeedURL()
            return try ArrICalFeedLink(
                serviceType: .sonarr,
                profileID: entry.id,
                displayName: entry.displayName,
                url: url,
                webcalURL: client.webcalURL(from: url)
            )
        case .radarr:
            guard let entry = activeRadarrEntry, entry.isConnected, let client = entry.client else {
                throw ArrError.noServiceConfigured
            }
            let url = try await client.iCalFeedURL()
            return try ArrICalFeedLink(
                serviceType: .radarr,
                profileID: entry.id,
                displayName: entry.displayName,
                url: url,
                webcalURL: client.webcalURL(from: url)
            )
        case .prowlarr, .bazarr:
            throw ArrError.noServiceConfigured
        }
    }

    func isConnected(_ serviceType: ArrServiceType) -> Bool {
        switch serviceType {
        case .sonarr: return sonarrConnected
        case .radarr: return radarrConnected
        case .prowlarr: return prowlarrConnected
        case .bazarr: return activeBazarrEntry?.isConnected ?? false
        }
    }

    /// Whether *any* server of this type is connected - the question a blended
    /// surface asks. `isConnected(_:)` reports only the active entry, so gating a
    /// union on it blanks the whole screen when the active HD server drops while
    /// the 4K server is still up and able to fill it.
    func hasAnyConnectedInstance(_ serviceType: ArrServiceType) -> Bool {
        switch serviceType {
        case .sonarr: hasAnyConnectedSonarrInstance
        case .radarr: hasAnyConnectedRadarrInstance
        case .prowlarr: hasAnyConnectedProwlarrInstance
        case .bazarr: hasAnyConnectedBazarrInstance
        }
    }

    func isConnecting(_ serviceType: ArrServiceType) -> Bool {
        switch serviceType {
        case .sonarr: return sonarrIsConnecting
        case .radarr: return radarrIsConnecting
        case .prowlarr: return prowlarrIsConnecting
        case .bazarr: return activeBazarrEntry?.isConnecting ?? false
        }
    }

    func connectionError(_ serviceType: ArrServiceType) -> String? {
        switch serviceType {
        case .sonarr: return sonarrConnectionError
        case .radarr: return radarrConnectionError
        case .prowlarr: return prowlarrConnectionError
        case .bazarr: return bazarrConnectionError
        }
    }

    func activeInstanceID(_ serviceType: ArrServiceType) -> UUID? {
        switch serviceType {
        case .sonarr: return activeSonarrInstanceID
        case .radarr: return activeRadarrInstanceID
        case .prowlarr: return activeProwlarrProfileID
        case .bazarr: return activeBazarrProfileID
        }
    }

    func isConnected(_ serviceType: ArrServiceType, profileID: UUID) -> Bool {

        switch serviceType {
        case .sonarr:
            sonarrInstances.first(where: { $0.id == profileID })?.isConnected ?? false
        case .radarr:
            radarrInstances.first(where: { $0.id == profileID })?.isConnected ?? false
        case .prowlarr:
            activeProwlarrProfileID == profileID && prowlarrConnected
        case .bazarr:
            bazarrInstances.first(where: { $0.id == profileID })?.isConnected ?? false
        }
    }

    func isConnecting(_ serviceType: ArrServiceType, profileID: UUID) -> Bool {

        switch serviceType {
        case .sonarr:
            sonarrInstances.first(where: { $0.id == profileID })?.isConnecting ?? false
        case .radarr:
            radarrInstances.first(where: { $0.id == profileID })?.isConnecting ?? false
        case .prowlarr:
            activeProwlarrProfileID == profileID && prowlarrIsConnecting
        case .bazarr:
            bazarrInstances.first(where: { $0.id == profileID })?.isConnecting ?? false
        }
    }

    var activeBazarrEntry: BazarrClientEntry? {
        if let id = activeBazarrProfileID, let entry = bazarrInstances.first(where: { $0.id == id }) {
            return entry
        }
        return bazarrInstances.first { $0.isConnected } ?? bazarrInstances.first
    }

    func resolvedProfile(
        for serviceType: ArrServiceType,
        in profiles: [ArrServiceProfile],
        allowErroredFallback: Bool = true
    ) -> ArrServiceProfile? {
        let activeID: UUID? = {
            switch serviceType {
            case .sonarr: return activeSonarrInstanceID
            case .radarr: return activeRadarrInstanceID
            case .prowlarr: return activeProwlarrProfileID
            case .bazarr: return activeBazarrProfileID
            }
        }()

        if let activeID, let activeProfile = profiles.first(where: { $0.id == activeID }) {
            let activeHasError = connectionErrors[activeProfile.id.uuidString] != nil
            if allowErroredFallback || !activeHasError {
                return activeProfile
            }
        }

        let matches = profiles.filter { $0.resolvedServiceType == serviceType && $0.isEnabled }
        if let connectedMatch = matches.first(where: { connectionErrors[$0.id.uuidString] == nil }) {
            return connectedMatch
        }

        guard allowErroredFallback else { return nil }
        return matches.sorted { $0.dateAdded > $1.dateAdded }.first
    }

    func resolvedProfile(
        for serviceType: ArrServiceType,
        allowErroredFallback: Bool = true
    ) -> ArrServiceProfile? {
        resolvedProfile(
            for: serviceType,
            in: storedProfiles,
            allowErroredFallback: allowErroredFallback
        )
    }

    func setupNotifications(for profile: ArrServiceProfile, workerURL: String, deviceToken: String) async throws {
        let client = try notificationClient(for: profile)
        let notificationName = notificationName(for: profile)
        let pushURL = try pushNotificationURL(from: workerURL)
        let notifications = try await client.getNotifications()
        let existing = notifications.first { $0.name == notificationName }
        let serviceType = profile.resolvedServiceType
        let sourceName = Self.notificationSourceName(for: profile)

        if let existing, trawlNotificationMatches(
            existing,
            pushURL: pushURL,
            deviceToken: deviceToken,
            serviceType: serviceType,
            sourceName: sourceName
        ) {
            return
        }

        let isSonarr = serviceType == .sonarr
        let isRadarr = serviceType == .radarr
        let isProwlarr = serviceType == .prowlarr

        let newNotification = ArrNotification(
            id: existing?.id,
            name: notificationName,
            onGrab: isProwlarr ? nil : true,
            onDownload: isProwlarr ? nil : true,
            onUpgrade: isProwlarr ? nil : true,
            onRename: isProwlarr ? nil : true,
            onHealthIssue: true,
            onApplicationUpdate: true,
            onSeriesAdd: isSonarr ? false : nil,
            onSeriesDelete: isSonarr ? false : nil,
            onEpisodeFileDelete: isSonarr ? false : nil,
            onEpisodeFileDeleteForUpgrade: isSonarr ? false : nil,
            onMovieAdded: isRadarr ? false : nil,
            onMovieDelete: isRadarr ? false : nil,
            onMovieFileDelete: isRadarr ? false : nil,
            onMovieFileDeleteForUpgrade: isRadarr ? false : nil,
            includeHealthWarnings: true,
            implementation: "Webhook",
            configContract: "WebhookSettings",
            fields: notificationFields(
                pushURL: pushURL,
                deviceToken: deviceToken,
                serviceType: serviceType,
                sourceName: sourceName
            ),
            tags: []
        )

        #if DEBUG
        if let encoded = try? JSONEncoder().encode(newNotification),
           var jsonString = String(data: encoded, encoding: .utf8) {
            jsonString = jsonString.replacingOccurrences(of: deviceToken, with: "[REDACTED]")
            print("--- Trawl Notification Payload (Redacted) ---")
            print(jsonString)
            print("---------------------------------------------")
        }
        #endif

        if existing != nil {
            _ = try await client.updateNotification(newNotification)
        } else {
            _ = try await client.createNotification(newNotification)
        }
    }

    func notificationSetupStatus(
        for profile: ArrServiceProfile,
        workerURL: String,
        deviceToken: String
    ) async throws -> ArrNotificationSetupStatus {
        let client = try notificationClient(for: profile)
        let notificationName = notificationName(for: profile)
        let pushURL = try pushNotificationURL(from: workerURL)
        let notifications = try await client.getNotifications()

        guard let existing = notifications.first(where: { $0.name == notificationName }) else {
            return .notAdded
        }

        return trawlNotificationMatches(
            existing,
            pushURL: pushURL,
            deviceToken: deviceToken,
            serviceType: profile.resolvedServiceType,
            sourceName: Self.notificationSourceName(for: profile)
        )
            ? .configured
            : .needsUpdate
    }

    func trawlNotification(
        for profile: ArrServiceProfile,
        workerURL: String,
        deviceToken: String
    ) async throws -> ArrNotification {
        let client = try notificationClient(for: profile)
        let notificationName = notificationName(for: profile)
        let pushURL = try pushNotificationURL(from: workerURL)
        let notifications = try await client.getNotifications()
        let existing = notifications.first { $0.name == notificationName }
        return notificationPayload(
            existing: existing,
            profile: profile,
            pushURL: pushURL,
            deviceToken: deviceToken
        )
    }

    func saveTrawlNotification(
        _ notification: ArrNotification,
        for profile: ArrServiceProfile,
        workerURL: String,
        deviceToken: String
    ) async throws {
        let client = try notificationClient(for: profile)
        let pushURL = try pushNotificationURL(from: workerURL)
        let payload = notificationPayload(
            existing: notification,
            profile: profile,
            pushURL: pushURL,
            deviceToken: deviceToken
        )

        if payload.id == nil {
            _ = try await client.createNotification(payload)
        } else {
            _ = try await client.updateNotification(payload)
        }
    }

    func testTrawlNotification(
        _ notification: ArrNotification,
        for profile: ArrServiceProfile,
        workerURL: String,
        deviceToken: String
    ) async throws {
        let client = try notificationClient(for: profile)
        let pushURL = try pushNotificationURL(from: workerURL)
        let payload = notificationPayload(
            existing: notification,
            profile: profile,
            pushURL: pushURL,
            deviceToken: deviceToken
        )
        try await client.testNotification(payload)
    }

    func trawlNotificationSendsGrab(
        for profile: ArrServiceProfile,
        workerURL: String,
        deviceToken: String
    ) async throws -> Bool {
        let client = try notificationClient(for: profile)
        let notificationName = notificationName(for: profile)
        let pushURL = try pushNotificationURL(from: workerURL)
        let notifications = try await client.getNotifications()

        guard let existing = notifications.first(where: { $0.name == notificationName }) else {
            return false
        }

        return trawlNotificationMatches(
            existing,
            pushURL: pushURL,
            deviceToken: deviceToken,
            serviceType: profile.resolvedServiceType,
            sourceName: Self.notificationSourceName(for: profile)
        ) && existing.onGrab == true
    }

    func tags(for profile: ArrServiceProfile) -> [ArrTag] {
        guard let serviceType = profile.resolvedServiceType else { return [] }

        switch serviceType {
        case .sonarr:
            return sonarrInstances.first(where: { $0.id == profile.id })?.tags ?? []
        case .radarr:
            return radarrInstances.first(where: { $0.id == profile.id })?.tags ?? []
        case .prowlarr:
            return prowlarrTags
        case .bazarr:
            return []
        }
    }

    // MARK: - Backward-compatible Sonarr computed properties

    var sonarrClient: SonarrAPIClient? {
        guard let entry = activeSonarrEntry, entry.isConnected else { return nil }
        return entry.client
    }
    var sonarrConnected: Bool { activeSonarrEntry?.isConnected ?? false }
    var sonarrIsConnecting: Bool {
        activeSonarrEntry?.isConnecting ?? sonarrInstances.contains { $0.isConnecting }
    }
    var sonarrConnectionError: String? {
        activeSonarrEntry?.connectionError ?? sonarrInstances.first?.connectionError
    }
    var sonarrQualityProfiles: [ArrQualityProfile] { activeSonarrEntry?.qualityProfiles ?? [] }
    var sonarrRootFolders: [ArrRootFolder] { activeSonarrEntry?.rootFolders ?? [] }
    var sonarrTags: [ArrTag] { activeSonarrEntry?.tags ?? [] }

    /// ID of the active Sonarr instance - use as `.task(id:)` trigger for view model recreation
    var activeSonarrInstanceID: UUID? { activeSonarrEntry?.id }
    var activeSonarrClientRevision: UUID? { activeSonarrEntry?.clientRevision }

    // MARK: - Backward-compatible Radarr computed properties

    var radarrClient: RadarrAPIClient? {
        guard let entry = activeRadarrEntry, entry.isConnected else { return nil }
        return entry.client
    }
    var radarrConnected: Bool { activeRadarrEntry?.isConnected ?? false }
    var radarrIsConnecting: Bool {
        activeRadarrEntry?.isConnecting ?? radarrInstances.contains { $0.isConnecting }
    }
    var radarrConnectionError: String? {
        activeRadarrEntry?.connectionError ?? radarrInstances.first?.connectionError
    }
    var radarrQualityProfiles: [ArrQualityProfile] { activeRadarrEntry?.qualityProfiles ?? [] }
    var radarrRootFolders: [ArrRootFolder] { activeRadarrEntry?.rootFolders ?? [] }
    var radarrTags: [ArrTag] { activeRadarrEntry?.tags ?? [] }

    /// ID of the active Radarr instance - use as `.task(id:)` trigger for view model recreation
    var activeRadarrInstanceID: UUID? { activeRadarrEntry?.id }
    var activeRadarrClientRevision: UUID? { activeRadarrEntry?.clientRevision }

    // MARK: - Instance switching

    func setActiveSonarr(_ profileID: UUID) {
        withAnimation(.snappy) {
            activeSonarrProfileID = profileID
        }
    }

    func setActiveRadarr(_ profileID: UUID) {
        withAnimation(.snappy) {
            activeRadarrProfileID = profileID
        }
    }

    func setActiveBazarr(_ profileID: UUID) {
        withAnimation(.snappy) {
            activeBazarrProfileID = profileID
        }
    }

    // MARK: - Initialization

    func initialize(from profiles: [ArrServiceProfile]) async {
        Self.normalizeQualityTiers(in: profiles)
        storedProfiles = profiles
        isInitializing = true
        defer { isInitializing = false }
        disconnectAll()

        // Pre-build instance placeholders so connecting state is visible immediately
        withAnimation(.snappy) {
            sonarrInstances = profiles
                .filter { $0.resolvedServiceType == .sonarr && $0.isEnabled }
                .map { SonarrClientEntry(id: $0.id, displayName: $0.displayName) }
            radarrInstances = profiles
                .filter { $0.resolvedServiceType == .radarr && $0.isEnabled }
                .map { RadarrClientEntry(id: $0.id, displayName: $0.displayName) }
            bazarrInstances = profiles
                .filter { $0.resolvedServiceType == .bazarr && $0.isEnabled }
                .map { BazarrClientEntry(id: $0.id, displayName: $0.displayName) }
        }

        // A profile can be re-pointed at a different server without changing its ID,
        // so treat every re-initialize as making the cached libraries stale. Items
        // are kept so the UI has something to render until the refetch lands.
        seriesLibrary.prune(keeping: Set(sonarrInstances.map(\.id)))
        movieLibrary.prune(keeping: Set(radarrInstances.map(\.id)))
        pruneInstanceFilter()
        invalidateLibraryCaches()

        for profile in profiles where profile.isEnabled {
            await connectService(profile)
        }

        await calendarViewModel.initialize()

        // Prefetch health and blocklist so nav subtitles are populated immediately on first navigation
        Task {
            async let h: Void = loadHealth()
            async let b: Void = loadBlocklist()
            _ = await (h, b)
        }
    }

    func syncProfiles(_ profiles: [ArrServiceProfile]) {
        storedProfiles = profiles
    }

    /// Gives an existing pair a tier each.
    ///
    /// The quality tier was added after multi-instance already worked, so a user
    /// who had configured two Sonarr servers has two profiles that both default to
    /// HD. Left alone they would badge identically and collide in the merged row.
    /// The older server keeps HD and the newer takes 4K, which matches how these
    /// setups are actually built - the 4K instance is the one added second.
    ///
    /// Idempotent: a set that already has one server per tier is untouched.
    static func normalizeQualityTiers(in profiles: [ArrServiceProfile]) {
        for serviceType in [ArrServiceType.sonarr, .radarr] {
            let matching = profiles
                .filter { $0.resolvedServiceType == serviceType }
                .sorted { $0.dateAdded < $1.dateAdded }
            guard matching.count > 1 else { continue }
            guard Set(matching.map(\.qualityTier)).count == 1 else { continue }

            for (index, profile) in matching.enumerated() {
                profile.qualityTier = index == 0 ? .hd : .uhd
            }
        }
    }

    /// Retry connecting a specific service type using the last known profiles.
    func retry(_ serviceType: ArrServiceType) async {
        let profiles = storedProfiles.filter { $0.resolvedServiceType == serviceType && $0.isEnabled }
        for profile in profiles {
            await connectService(profile)
        }
    }

    /// Retry only profiles that are configured but not currently connected or connecting.
    /// Safe to call on foreground return - does not reset already-connected profiles.
    /// The decision is per profile (not per service type) so a failed secondary
    /// instance is retried even while another instance of the same type is healthy.
    /// A library pull limits the sweep to its own service; Downloads and the app
    /// lifecycle use the default to retry every configured Arr service.
    func retryDisconnected(limitedTo requestedType: ArrServiceType? = nil) async {
        guard !isInitializing else { return }
        // Something outside the poller decided now is worth another try - the
        // retry scheduler firing, or the app coming back to the foreground. Let
        // the queue cadence start over with it rather than serving out a backoff
        // accumulated during an outage that may well be finished.
        queueBackoff.reset()
        // Same for the evidence behind a disconnect: failures counted before the
        // app was backgrounded say nothing about the network it has woken up on.
        if let requestedType {
            let profileIDs = Set(storedProfiles.filter { $0.resolvedServiceType == requestedType }.map(\.id))
            instanceTransportFailures = instanceTransportFailures.filter { !profileIDs.contains($0.key) }
        } else {
            instanceTransportFailures.removeAll()
        }
        for serviceType in ArrServiceType.allCases {
            if let requestedType, requestedType != serviceType { continue }
            let profiles = storedProfiles.filter { $0.resolvedServiceType == serviceType && $0.isEnabled }
            guard !profiles.isEmpty else { continue }
            for profile in profiles {
                guard !isConnected(serviceType, profileID: profile.id), !isConnecting(serviceType, profileID: profile.id) else { continue }
                await connectService(profile)
            }
        }
    }

    /// Connect a single service profile.
    func connectService(_ profile: ArrServiceProfile) async {
        guard let serviceType = profile.resolvedServiceType else {
            connectionErrors[profile.id.uuidString] = "Invalid service type: \(profile.serviceType)"
            return
        }

        // Record the profile if this is the first the manager has seen of it.
        // `storedProfiles` is the only place the quality tier lives, so a server
        // connected without going through `initialize(from:)` - a freshly added
        // one, or a test driving `connectService` directly - would otherwise badge
        // as HD whatever it actually is.
        if let index = storedProfiles.firstIndex(where: { $0.id == profile.id }) {
            storedProfiles[index] = profile
        } else {
            storedProfiles.append(profile)
        }

        setConnecting(true, for: serviceType, id: profile.id)
        // Whatever this attempt concludes supersedes the failures that led here: a
        // success clears the outage, and a failure is recorded by `setError` on its
        // own terms rather than by a counter left over from the previous client.
        instanceTransportFailures.removeValue(forKey: profile.id)
        defer { setConnecting(false, for: serviceType, id: profile.id) }

        do {
            guard let apiKey = try await KeychainHelper.shared.read(key: profile.apiKeyKeychainKey),
                  !apiKey.isEmpty else {
                let msg = "API key not found in Keychain."
                connectionErrors[profile.id.uuidString] = msg
                setError(msg, for: serviceType, id: profile.id)
                return
            }

            switch serviceType {
            case .sonarr:
                let client = SonarrAPIClient(
                    baseURL: profile.hostURL,
                    apiKey: apiKey,
                    allowsUntrustedTLS: profile.allowsUntrustedTLS
                )
                _ = try await client.getSystemStatus()
                async let qp = client.getQualityProfiles()
                async let rf = client.getRootFolders()
                async let t = client.getTags()
                let (fetchedProfiles, folders, fetchedTags) = try await (qp, rf, t)

                if sonarrInstances.contains(where: { $0.id == profile.id }) {
                    updateEntry(in: &sonarrInstances, id: profile.id) { entry in
                        entry.client = client
                        entry.clientRevision = UUID()
                        entry.isConnected = true
                        entry.connectionError = nil
                        entry.qualityProfiles = fetchedProfiles
                        entry.rootFolders = folders
                        entry.tags = fetchedTags
                    }
                    seriesLibrary.invalidate(profile.id)
                } else {
                    // Profile was added after initialization
                    var entry = SonarrClientEntry(id: profile.id, displayName: profile.displayName)
                    entry.client = client
                    entry.isConnected = true
                    entry.qualityProfiles = fetchedProfiles
                    entry.rootFolders = folders
                    entry.tags = fetchedTags
                    withAnimation(.snappy) {
                        sonarrInstances.append(entry)
                    }
                }
                if activeSonarrProfileID == nil {
                    withAnimation(.snappy) {
                        activeSonarrProfileID = profile.id
                    }
                }
                connectionErrors.removeValue(forKey: profile.id.uuidString)

            case .radarr:
                let client = RadarrAPIClient(
                    baseURL: profile.hostURL,
                    apiKey: apiKey,
                    allowsUntrustedTLS: profile.allowsUntrustedTLS
                )
                _ = try await client.getSystemStatus()
                async let qp = client.getQualityProfiles()
                async let rf = client.getRootFolders()
                async let t = client.getTags()
                let (fetchedProfiles, folders, fetchedTags) = try await (qp, rf, t)

                if radarrInstances.contains(where: { $0.id == profile.id }) {
                    updateEntry(in: &radarrInstances, id: profile.id) { entry in
                        entry.client = client
                        entry.clientRevision = UUID()
                        entry.isConnected = true
                        entry.connectionError = nil
                        entry.qualityProfiles = fetchedProfiles
                        entry.rootFolders = folders
                        entry.tags = fetchedTags
                    }
                    movieLibrary.invalidate(profile.id)
                } else {
                    var entry = RadarrClientEntry(id: profile.id, displayName: profile.displayName)
                    entry.client = client
                    entry.isConnected = true
                    entry.qualityProfiles = fetchedProfiles
                    entry.rootFolders = folders
                    entry.tags = fetchedTags
                    withAnimation(.snappy) {
                        radarrInstances.append(entry)
                    }
                }
                if activeRadarrProfileID == nil {
                    withAnimation(.snappy) {
                        activeRadarrProfileID = profile.id
                    }
                }
                connectionErrors.removeValue(forKey: profile.id.uuidString)

            case .prowlarr:
                let client = ProwlarrAPIClient(
                    baseURL: profile.hostURL,
                    apiKey: apiKey,
                    allowsUntrustedTLS: profile.allowsUntrustedTLS
                )
                _ = try await client.getSystemStatus()
                let fetchedTags = (try? await client.getTags()) ?? []
                if activeProwlarrProfileID == nil || activeProwlarrProfileID == profile.id {
                    withAnimation(.snappy) {
                        prowlarrClient = client
                        activeProwlarrProfileID = profile.id
                        prowlarrConnected = true
                        prowlarrConnectionError = nil
                        prowlarrTags = fetchedTags
                    }
                }
                connectionErrors.removeValue(forKey: profile.id.uuidString)

            case .bazarr:
                let client = BazarrAPIClient(
                    baseURL: profile.hostURL,
                    apiKey: apiKey,
                    allowsUntrustedTLS: profile.allowsUntrustedTLS
                )
                _ = try await client.getSystemStatus()
                async let lp = client.getLanguageProfiles()
                async let lang = client.getLanguages()
                let (profiles, languages) = try await (lp, lang)

                if bazarrInstances.contains(where: { $0.id == profile.id }) { updateEntry(in: &bazarrInstances, id: profile.id) { entry in
                        entry.client = client
                        entry.isConnected = true
                        entry.connectionError = nil
                        entry.languageProfiles = profiles
                        entry.languages = languages
                    }
                } else {
                    var entry = BazarrClientEntry(id: profile.id, displayName: profile.displayName)
                    entry.client = client
                    entry.isConnected = true
                    entry.languageProfiles = profiles
                    entry.languages = languages
                    withAnimation(.snappy) {
                        bazarrInstances.append(entry)
                    }
                }
                if activeBazarrProfileID == nil {
                    withAnimation(.snappy) {
                        activeBazarrProfileID = profile.id
                    }
                }
                connectionErrors.removeValue(forKey: profile.id.uuidString)
                Task { await refreshBazarrSubtitleCache(for: profile.id, client: client) }
            }
        } catch {
            connectionErrors[profile.id.uuidString] = error.localizedDescription
            setError(error.localizedDescription, for: serviceType, id: profile.id)
        }
    }

    /// Refills one Bazarr's subtitle cache.
    ///
    /// The write is dropped if the entry has moved to a different client while the
    /// two fetches were in flight. `connectService` kicks this off in an unawaited
    /// `Task`, so repointing a Bazarr profile at another host leaves the previous
    /// host's refresh still running against the client it captured - and with no
    /// guard, whichever finishes *last* wins. A slower old host therefore overwrote
    /// the new host's cache with the old server's subtitle state, which then served
    /// every `cachedBazarrSeries`/`cachedBazarrMovie` lookup until something
    /// refreshed it again. Identity is the exact invariant, so it is what gets
    /// compared: the client this refresh used must still be the entry's client.
    func refreshBazarrSubtitleCache(for id: UUID, client: BazarrAPIClient) async {
        async let seriesPage = try? client.getSeries(start: 0, length: -1)
        async let moviesPage = try? client.getMovies(start: 0, length: -1)
        let (series, movies) = await (seriesPage, moviesPage)
        guard bazarrInstances.first(where: { $0.id == id })?.client === client else { return }
        updateEntry(in: &bazarrInstances, id: id) { entry in
            if let s = series { entry.cachedSeries = s.data }
            if let m = movies { entry.cachedMovies = m.data }
        }
    }

    func refreshActiveBazarrSubtitleCache() async {
        guard let entry = activeBazarrEntry, let client = entry.client else { return }
        await refreshBazarrSubtitleCache(for: entry.id, client: client)
    }

    func updateBazarrLanguageProfiles(for id: UUID, profiles: [BazarrLanguageProfile], languages: [BazarrLanguage]) {
        updateEntry(in: &bazarrInstances, id: id) { entry in
            entry.languageProfiles = profiles
            entry.languages = languages
        }
    }

    func getBazarrEpisodes(forSonarrSeriesId sonarrSeriesId: Int) async throws -> [BazarrEpisode] {
        guard let client = activeBazarrEntry?.client else { return [] }
        let episodes = try await client.getEpisodes(seriesIds: [sonarrSeriesId])
        await refreshActiveBazarrSubtitleCache()
        return episodes
    }

    /// Cached Bazarr movie for a Radarr id, if Bazarr is connected and tracking it.
    ///
    /// Indexed rather than scanned. Every library row asks for this while it
    /// renders, so a linear scan made list rendering O(rows x cached movies) per
    /// frame - 152ms of a 28-second scroll on device, most of it copying
    /// `BazarrMovie` values in and out of the search.
    func cachedBazarrMovie(forRadarrId radarrId: Int) -> BazarrMovie? {
        guard let entry = activeBazarrEntry, entry.isConnected else { return nil }
        return bazarrMovieIndex(for: entry)[radarrId]
    }

    /// Cached Bazarr series for a Sonarr id, if Bazarr is connected and tracking it.
    func cachedBazarrSeries(forSonarrSeriesId sonarrId: Int) -> BazarrSeries? {
        guard let entry = activeBazarrEntry, entry.isConnected else { return nil }
        return bazarrSeriesIndex(for: entry)[sonarrId]
    }

    /// The indexes are rebuilt whenever the cache they describe is replaced, which
    /// only happens on a subtitle-cache refresh - not per row and not per frame.
    private func bazarrMovieIndex(for entry: BazarrClientEntry) -> [Int: BazarrMovie] {
        if bazarrIndexKey == entry.id, bazarrIndexCount == entry.cachedMovies.count + entry.cachedSeries.count {
            return bazarrMovieLookup
        }
        rebuildBazarrIndexes(for: entry)
        return bazarrMovieLookup
    }

    private func bazarrSeriesIndex(for entry: BazarrClientEntry) -> [Int: BazarrSeries] {
        if bazarrIndexKey == entry.id, bazarrIndexCount == entry.cachedMovies.count + entry.cachedSeries.count {
            return bazarrSeriesLookup
        }
        rebuildBazarrIndexes(for: entry)
        return bazarrSeriesLookup
    }

    private func rebuildBazarrIndexes(for entry: BazarrClientEntry) {
        bazarrMovieLookup = Dictionary(
            entry.cachedMovies.map { ($0.radarrId, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        bazarrSeriesLookup = Dictionary(
            entry.cachedSeries.map { ($0.sonarrSeriesId, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        bazarrIndexKey = entry.id
        bazarrIndexCount = entry.cachedMovies.count + entry.cachedSeries.count
    }

    @ObservationIgnored private var bazarrMovieLookup: [Int: BazarrMovie] = [:]
    @ObservationIgnored private var bazarrSeriesLookup: [Int: BazarrSeries] = [:]
    @ObservationIgnored private var bazarrIndexKey: UUID?
    @ObservationIgnored private var bazarrIndexCount: Int = -1

    /// Unified subtitle coverage for a movie, merging Bazarr (when tracking) with
    /// the embedded subtitle tracks reported by Radarr's media info.
    func subtitleCoverage(for movie: RadarrMovie) -> SubtitleCoverage {
        SubtitleCoverage.coverage(
            bazarrMovie: cachedBazarrMovie(forRadarrId: movie.id),
            embeddedSubtitles: movie.movieFile?.mediaInfo?.subtitles,
            hasFile: movie.hasFile == true || movie.movieFile != nil
        )
    }

    /// Unified subtitle coverage for a series. In list contexts the embedded
    /// (Sonarr) episode-file data isn't loaded, so this reflects Bazarr tracking
    /// only and returns `.unknown` when Bazarr isn't managing the series.
    func subtitleCoverage(for series: SonarrSeries) -> SubtitleCoverage {
        SubtitleCoverage.coverage(
            bazarrSeries: cachedBazarrSeries(forSonarrSeriesId: series.id),
            embeddedSubtitleFileCount: nil,
            episodeFileCount: nil
        )
    }

    /// Disconnect all services.
    func disconnectAll() {
        withAnimation(.snappy) {
            sonarrInstances = []
            radarrInstances = []
            bazarrInstances = []
            activeSonarrProfileID = nil
            activeRadarrProfileID = nil
            activeBazarrProfileID = nil
            prowlarrClient = nil
            activeProwlarrProfileID = nil
            prowlarrConnected = false
            prowlarrIsConnecting = false
            prowlarrConnectionError = nil
            prowlarrTags = []
        }
        connectionErrors.removeAll()
        sonarrHealthChecks = []
        radarrHealthChecks = []
        prowlarrHealthChecks = []
        sonarrBlocklist = []
        radarrBlocklist = []
        sonarrImportListExclusions = []
        radarrImportListExclusions = []
        blocklistError = nil
        importListExclusionsError = nil
    }

    /// Disconnect a single service and clear any cached state.
    func disconnectService(_ serviceType: ArrServiceType, profileID: UUID? = nil) {
        switch serviceType {
        case .sonarr:
            if let id = profileID {
                connectionErrors.removeValue(forKey: id.uuidString)
                withAnimation(.snappy) {
                    sonarrInstances.removeAll { $0.id == id }
                    if activeSonarrProfileID == id {
                        activeSonarrProfileID = sonarrInstances
                            .first(where: { $0.isConnected })?
                            .id ?? sonarrInstances.first?.id
                    }
                }
            } else {
                withAnimation(.snappy) {
                    sonarrInstances = []
                    activeSonarrProfileID = nil
                }
            }
        case .radarr:
            if let id = profileID {
                connectionErrors.removeValue(forKey: id.uuidString)
                withAnimation(.snappy) {
                    radarrInstances.removeAll { $0.id == id }
                    if activeRadarrProfileID == id {
                        activeRadarrProfileID = radarrInstances
                            .first(where: { $0.isConnected })?
                            .id ?? radarrInstances.first?.id
                    }
                }
            } else {
                withAnimation(.snappy) {
                    radarrInstances = []
                    activeRadarrProfileID = nil
                }
            }
        case .prowlarr:
            if profileID == nil || activeProwlarrProfileID == profileID {
                withAnimation(.snappy) {
                    prowlarrClient = nil
                    activeProwlarrProfileID = nil
                    prowlarrConnected = false
                    prowlarrConnectionError = nil
                    prowlarrTags = []
                }
            }
            if let id = profileID {
                connectionErrors.removeValue(forKey: id.uuidString)
            }
        case .bazarr:
            if let id = profileID {
                connectionErrors.removeValue(forKey: id.uuidString)
                withAnimation(.snappy) {
                    bazarrInstances.removeAll { $0.id == id }
                    if activeBazarrProfileID == id {
                        activeBazarrProfileID = bazarrInstances
                            .first(where: { $0.isConnected })?
                            .id ?? bazarrInstances.first?.id
                    }
                }
            } else {
                withAnimation(.snappy) {
                    bazarrInstances = []
                    activeBazarrProfileID = nil
                }
            }
        }
    }

    /// Test a connection without persisting it.
    func testConnection(hostURL: String, apiKey: String, serviceType: ArrServiceType, allowsUntrustedTLS: Bool = false) async throws -> ArrSystemStatus {
        switch serviceType {
        case .prowlarr:
            let client = ProwlarrAPIClient(baseURL: hostURL, apiKey: apiKey, allowsUntrustedTLS: allowsUntrustedTLS)
            return try await client.getSystemStatus()
        case .bazarr:
            let client = BazarrAPIClient(baseURL: hostURL, apiKey: apiKey, allowsUntrustedTLS: allowsUntrustedTLS)
            let status = try await client.getSystemStatus()
            return ArrSystemStatus(
                appName: "Bazarr",
                instanceName: "Bazarr",
                version: status.bazarrVersion,
                buildTime: nil,
                isDebug: nil,
                isProduction: nil,
                isAdmin: nil,
                isUserInteractive: nil,
                startupPath: status.bazarrDirectory,
                appData: status.bazarrConfigDirectory,
                osName: status.operatingSystem,
                osVersion: nil,
                isDocker: nil,
                isLinux: nil,
                isOsx: nil,
                isWindows: nil,
                urlBase: nil,
                runtimeVersion: status.pythonVersion,
                runtimeName: "Python"
            )
        default:
            // Sonarr & Radarr both speak /api/v3 - use the base actor's HTTP primitive
            // directly so this path doesn't need a service-specific wrapper.
            let client = ArrAPIClient(baseURL: hostURL, apiKey: apiKey, allowsUntrustedTLS: allowsUntrustedTLS)
            let status: ArrSystemStatus = try await client.get("/api/v3/system/status")
            return status
        }
    }

    // MARK: - Shared library access

    /// Every visible Sonarr server's library as one flat union, from cache when it
    /// was fetched within `maxAge` and from the server otherwise. `maxAge: 0` (the
    /// default) always refetches; pass `ArrLibraryCache.appearMaxAge` for
    /// appear-time refreshes.
    ///
    /// Each item is stamped with the server that returned it, so callers can route
    /// a command back to its owner. Callers that want one row per title rather
    /// than one per server copy read `mergedSeriesLibrary`.
    @discardableResult
    func loadSeriesLibrary(maxAge: TimeInterval = 0) async throws -> [SonarrSeries] {
        try await loadSeriesUnion(maxAge: maxAge)
    }

    /// Every visible Radarr server's library. See `loadSeriesLibrary(maxAge:)`.
    @discardableResult
    func loadMovieLibrary(maxAge: TimeInterval = 0) async throws -> [RadarrMovie] {
        try await loadMovieUnion(maxAge: maxAge)
    }

    /// Warms both libraries in the background so the Series and Movies tabs have
    /// content the first time they're opened instead of starting a multi-megabyte
    /// fetch on appear. Errors are swallowed: this is opportunistic, and every
    /// consumer still loads (and surfaces failures) on its own.
    func prefetchLibraries() {
        guard !connectedSonarr.isEmpty || !connectedRadarr.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            async let series: Void = { _ = try? await self.loadSeriesLibrary(maxAge: ArrLibraryCachePolicy.appearMaxAge) }()
            async let movies: Void = { _ = try? await self.loadMovieLibrary(maxAge: ArrLibraryCachePolicy.appearMaxAge) }()
            _ = await (series, movies)
        }
    }

    /// Marks both libraries stale without clearing them, so the next appear-time
    /// load refetches while the UI keeps showing what it already has.
    func invalidateLibraryCaches() {
        seriesLibrary.invalidateAll()
        movieLibrary.invalidateAll()
    }

    // MARK: - Download queue cache

    /// Every cached queue row tagged with the server it came from, Sonarr first.
    /// The tag carries both the service and the specific instance, so a download
    /// row can name the server that is fetching it and a removal can be sent back
    /// to that same server.
    var queueItemsBySource: [ArrInstanced<ArrQueueItem>] {
        sonarrQueue + radarrQueue
    }

    /// Refreshes the cached queue and history across every visible instance of
    /// both services in parallel, errors folded into one string. No-ops while a
    /// refresh is already in flight so overlapping polls can't stack.
    /// Refreshes the merged queue and history.
    ///
    /// Every assignment below is guarded on the value actually differing.
    /// `@Observable` notifies on *assignment*, not on change, so the previous
    /// unconditional writes invalidated every observing view twice per 5-second
    /// poll even when the servers returned byte-identical data - which is what
    /// closed an open toolbar menu on a detail screen every few seconds.
    ///
    /// This cannot make the UI staler: a skipped assignment is one where the new
    /// value equals the old, so the frame it would have produced is the frame
    /// already on screen. Any real change still assigns and still notifies.
    func refreshQueues() async {
        guard !isRefreshingQueues else { return }
        isRefreshingQueues = true
        defer { isRefreshingQueues = false }

        // The spinner is a first-load affordance only, so the flag is only worth
        // flipping - and notifying about - before that first load completes.
        let isFirstLoad = !hasLoadedQueueOnce
        if isFirstLoad { isLoadingQueue = true }
        defer {
            if isFirstLoad {
                isLoadingQueue = false
                hasLoadedQueueOnce = true
            }
        }

        let sonarr = visibleSonarr
        let radarr = visibleRadarr
        guard !sonarr.isEmpty || !radarr.isEmpty else {
            if !sonarrQueue.isEmpty { sonarrQueue = [] }
            if !radarrQueue.isEmpty { radarrQueue = [] }
            if !sonarrHistory.isEmpty { sonarrHistory = [] }
            if !radarrHistory.isEmpty { radarrHistory = [] }
            if queueError != nil { queueError = nil }
            return
        }

        async let s = fanOutQueueSnapshots(sonarr, existingHistory: sonarrHistory)
        async let r = fanOutQueueSnapshots(radarr, existingHistory: radarrHistory)
        let (sv, rv) = await (s, r)
        // Backgrounding stops the poller and a closed sheet ends its pull to
        // refresh, both mid-request. Every fetch then throws CancellationError,
        // which is not a server failing: keep the rows and history on screen and
        // the error as it was, and leave the backoff alone.
        guard !Task.isCancelled else { return }
        // Compared at the call site, deliberately. A generic `assign(&x, v)` helper
        // does not work here: passing an `@Observable` property `inout` performs a
        // get *and* a set, so the registrar fires the mutation even when the value
        // is unchanged - which is the whole thing being avoided.
        if sonarrQueue != sv.queue { sonarrQueue = sv.queue }
        if sonarrHistory != sv.history { sonarrHistory = sv.history }
        if radarrQueue != rv.queue { radarrQueue = rv.queue }
        if radarrHistory != rv.history { radarrHistory = rv.history }
        let errors = sv.errors + rv.errors
        let newError = errors.isEmpty ? nil : errors.joined(separator: "\n")
        if queueError != newError { queueError = newError }

        // Only a clean sweep counts as a failure. `fanOutQueueSnapshots` reports
        // one error per instance it could not reach, so as long as a single server
        // answered there is live data worth refreshing at the normal cadence, and
        // slowing the poll would punish the healthy instance for the sick one's
        // outage - exactly the HD/4K case the fan-out exists to handle.
        if errors.count == sonarr.count + radarr.count {
            queueBackoff.recordFailure()
        } else {
            queueBackoff.recordSuccess()
        }
    }


    /// Fetches queue and history from every instance of one service concurrently.
    /// One server being down degrades its own rows only - the other instance's
    /// queue still renders, which matters when a 4K server is offline and the HD
    /// one is happily downloading.
    private func fanOutQueueSnapshots<C: SharedArrClient>(
        _ instances: [(ref: ArrInstanceRef, client: C)],
        existingHistory: [ArrInstanced<ArrHistoryRecord>]
    ) async -> (queue: [ArrInstanced<ArrQueueItem>], history: [ArrInstanced<ArrHistoryRecord>], errors: [String]) {
        var queue: [ArrInstanced<ArrQueueItem>] = []
        var history: [ArrInstanced<ArrHistoryRecord>] = []
        var errors: [String] = []

        for (ref, client) in instances {
            let previousHistory = existingHistory
                .filter { $0.instance.id == ref.id }
                .map(\.value)
            let snapshot = await fetchQueueSnapshot(client, ref: ref, previousHistory: previousHistory)
            queue += snapshot.queue.instanced(on: ref)
            history += snapshot.history.instanced(on: ref)
            if let error = snapshot.error { errors.append(error) }
        }
        return (queue, history, errors)
    }

    /// Starts the one shared queue poller. Idempotent - the `nil` check is what
    /// guarantees a single timer however many callers ask for one.
    func startQueuePolling() {
        guard queuePollingTask == nil else { return }
        queuePollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.currentQueuePollingInterval else { return }
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                await self.refreshQueues()
            }
        }
    }

    /// Stops the poller. The fast-cadence refcount deliberately survives: it tracks
    /// which views are on screen, not whether the timer happens to be running, so a
    /// backgrounded app resumes at the cadence it left with.
    func stopQueuePolling() {
        queuePollingTask?.cancel()
        queuePollingTask = nil
    }

    /// Asks for the fast cadence while a queue-facing view is on screen. Refcounted
    /// so two overlapping requesters can't leave the poller stuck fast.
    func beginFastQueuePolling() {
        fastQueuePollingRequests += 1
        if fastQueuePollingRequests == 1 { restartQueuePollingIfRunning() }
    }

    func endFastQueuePolling() {
        guard fastQueuePollingRequests > 0 else { return }
        fastQueuePollingRequests -= 1
        if fastQueuePollingRequests == 0 { restartQueuePollingIfRunning() }
    }

    private var queuePollingInterval: TimeInterval {
        fastQueuePollingRequests > 0 ? fastQueuePollingInterval : slowQueuePollingInterval
    }

    /// Stretches the automatic cadence while *every* visible instance is failing.
    /// In practice this only ever moves the fast cadence: `PollBackoff` never
    /// returns less than the base, and the slow tick is already a minute - the
    /// ladder's own ceiling - so a backgrounded Downloads tab is unaffected.
    @ObservationIgnored private var queueBackoff = PollBackoff()

    private var currentQueuePollingInterval: TimeInterval {
        queueBackoff.interval(base: queuePollingInterval)
    }

    /// A cadence change only lands on the next tick, and the slow tick is a minute
    /// long - reissue the timer so opening Downloads doesn't have to wait it out.
    /// Still exactly one timer: the old task is cancelled before the new one starts.
    private func restartQueuePollingIfRunning() {
        guard queuePollingTask != nil else { return }
        queuePollingTask?.cancel()
        queuePollingTask = nil
        startQueuePolling()
    }

    /// The queue poller is the manager's own periodic request against every connected
    /// instance, which makes it the one place that sees a server stop answering without
    /// anybody having to open a screen. It reports both outcomes to
    /// `recordInstanceOutcome(_:error:)` - unlike the library loads, which can be served
    /// from cache and so cannot testify that a server is up.
    private func fetchQueueSnapshot<C: SharedArrClient>(
        _ client: C?,
        ref: ArrInstanceRef,
        previousHistory: [ArrHistoryRecord]
    ) async -> ArrQueueSnapshot {
        guard let client else { return .empty }
        do {
            async let queue = client.getQueue(page: 1, pageSize: 100, timeoutInterval: TrawlTimeout.poll)
            let firstHistoryPage = try await client.getHistory(page: 1, pageSize: 100, timeoutInterval: TrawlTimeout.poll)
            let history = try await fetchCompleteHistory(
                firstPage: firstHistoryPage,
                previous: previousHistory,
                client: client
            )
            let queuePage = try await queue
            recordInstanceOutcome(ref, error: nil)
            return ArrQueueSnapshot(
                queue: queuePage.records ?? [],
                history: history,
                error: nil
            )
        } catch {
            recordInstanceOutcome(ref, error: error)
            return ArrQueueSnapshot(
                queue: [],
                history: [],
                error: "\(ref.displayName): \(error.localizedDescription)"
            )
        }
    }

    /// Returns the complete history ledger while keeping the fast queue poll cheap.
    /// A routine first-page refresh reuses the already-loaded tail. Missing pages
    /// are requested only on the first load or when the server reports a larger
    /// total than the cache can satisfy.
    private func fetchCompleteHistory<C: SharedArrClient>(
        firstPage: ArrHistoryPage,
        previous: [ArrHistoryRecord],
        client: C
    ) async throws -> [ArrHistoryRecord] {
        var records = firstPage.records ?? []
        let total = max(firstPage.totalRecords ?? records.count, records.count)
        guard records.count < total else { return Array(records.prefix(total)) }

        var seen = Set(records.map(\.id))
        if previous.count >= total {
            for record in previous where seen.insert(record.id).inserted {
                records.append(record)
            }
            return Array(records.prefix(total))
        }

        let pageSize = max(firstPage.pageSize ?? 100, 1)
        for pageNumber in Self.remainingHistoryPages(total: total, pageSize: pageSize) {
            try Task.checkCancellation()
            let page = try await client.getHistory(
                page: pageNumber,
                pageSize: pageSize,
                timeoutInterval: TrawlTimeout.poll
            )
            let pageRecords = page.records ?? []
            guard !pageRecords.isEmpty else { break }
            for record in pageRecords where seen.insert(record.id).inserted {
                records.append(record)
            }
        }
        return Array(records.prefix(total))
    }

    nonisolated static func remainingHistoryPages(total: Int, pageSize: Int) -> [Int] {
        guard pageSize > 0, total > pageSize else { return [] }
        let pageCount = Int(ceil(Double(total) / Double(pageSize)))
        return Array(2...pageCount)
    }

    // MARK: - Health & Blocklist

    /// Health across every visible instance. A check keeps the identity of the
    /// server that raised it: "download client unavailable" on the 4K server and
    /// the same message on the HD server are two different problems with two
    /// different fixes, and collapsing them would hide one of them.
    func loadHealth() async {
        let sonarr = visibleSonarr
        let radarr = visibleRadarr
        guard !sonarr.isEmpty || !radarr.isEmpty || prowlarrConnected else {
            sonarrHealthChecks = []
            radarrHealthChecks = []
            prowlarrHealthChecks = []
            return
        }
        isLoadingHealth = true
        defer { isLoadingHealth = false }

        async let s = fanOutHealth(sonarr)
        async let r = fanOutHealth(radarr)
        async let p = fetchHealth(prowlarrClient)
        let (sv, rv, pv) = await (s, r, p)
        sonarrHealthChecks = sv
        radarrHealthChecks = rv
        prowlarrHealthChecks = prowlarrRef.map { pv.instanced(on: $0) } ?? []
    }

    func loadBlocklist() async {
        let sonarr = visibleSonarr
        let radarr = visibleRadarr
        guard !sonarr.isEmpty || !radarr.isEmpty else {
            sonarrBlocklist = []
            radarrBlocklist = []
            blocklistError = nil
            return
        }
        isLoadingBlocklist = true
        defer { isLoadingBlocklist = false }

        async let s = fanOutBlocklist(sonarr)
        async let r = fanOutBlocklist(radarr)
        let (sv, rv) = await (s, r)
        sonarrBlocklist = sv.items
        radarrBlocklist = rv.items
        let errors = sv.errors + rv.errors
        blocklistError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    func loadImportListExclusions() async {
        let sonarr = visibleSonarr
        let radarr = visibleRadarr
        guard !sonarr.isEmpty || !radarr.isEmpty else {
            sonarrImportListExclusions = []
            radarrImportListExclusions = []
            importListExclusionsError = nil
            return
        }
        isLoadingImportListExclusions = true
        defer { isLoadingImportListExclusions = false }

        async let s = fanOutImportListExclusions(sonarr)
        async let r = fanOutImportListExclusions(radarr)
        let (sv, rv) = await (s, r)
        sonarrImportListExclusions = sv.items
        radarrImportListExclusions = rv.items
        let errors = sv.errors + rv.errors
        importListExclusionsError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    private var prowlarrRef: ArrInstanceRef? { refs(for: .prowlarr).first }

    private func fanOutHealth<C: SharedArrClient>(
        _ instances: [(ref: ArrInstanceRef, client: C)]
    ) async -> [ArrInstanced<ArrHealthCheck>] {
        var all: [ArrInstanced<ArrHealthCheck>] = []
        for (ref, client) in instances {
            all += await fetchHealth(client).instanced(on: ref)
        }
        return all
    }

    private func fanOutBlocklist<C: SharedArrClient>(
        _ instances: [(ref: ArrInstanceRef, client: C)]
    ) async -> (items: [ArrInstanced<ArrBlocklistItem>], errors: [String]) {
        var items: [ArrInstanced<ArrBlocklistItem>] = []
        var errors: [String] = []
        for (ref, client) in instances {
            let result = await fetchBlocklist(client, serviceName: ref.displayName)
            items += result.items.instanced(on: ref)
            if let error = result.error { errors.append(error) }
        }
        return (items, errors)
    }

    private func fanOutImportListExclusions<C: SharedArrClient>(
        _ instances: [(ref: ArrInstanceRef, client: C)]
    ) async -> (items: [ArrInstanced<ArrImportListExclusion>], errors: [String]) {
        var items: [ArrInstanced<ArrImportListExclusion>] = []
        var errors: [String] = []
        for (ref, client) in instances {
            let result = await fetchImportListExclusions(client, serviceName: ref.displayName)
            items += result.items.instanced(on: ref)
            if let error = result.error { errors.append(error) }
        }
        return (items, errors)
    }

    /// The client for one specific server, whatever its service.
    ///
    /// Every row in a unified list knows the instance it came from, so every
    /// command issued from one can be sent back to that instance rather than to
    /// whichever server happened to be active. Sending a delete to the wrong half
    /// of an HD/4K pair either fails or, worse, succeeds against a different row
    /// that happens to share the ID.
    func sharedClient(for ref: ArrInstanceRef) -> (any SharedArrClient)? {
        switch ref.serviceType {
        case .sonarr: sonarrClient(for: ref.id)
        case .radarr: radarrClient(for: ref.id)
        case .prowlarr: prowlarrClient
        case .bazarr: nil
        }
    }

    /// Removes one blocklist row from the server that holds it. The local row is
    /// dropped only once the server confirms, otherwise it disappears from the UI
    /// while still existing upstream.
    func removeBlocklistItem(_ item: ArrInstanced<ArrBlocklistItem>) async {
        guard let client = sharedClient(for: item.instance) else { return }
        do {
            try await client.deleteBlocklistItem(id: item.value.id)
            removeBlocklistRows(matching: [item.id], serviceType: item.instance.serviceType)
        } catch {
            // Deletion failed, keep the row.
        }
    }

    /// Clears a selection that may span both instances of both services, one
    /// server at a time, keeping the rows of any server whose delete failed.
    func clearBlocklist(_ items: [ArrInstanced<ArrBlocklistItem>]) async {
        for (instance, group) in Dictionary(grouping: items, by: \.instance) {
            guard let client = sharedClient(for: instance) else { continue }
            do {
                try await client.deleteBlocklistItems(ids: group.map(\.value.id))
                removeBlocklistRows(matching: Set(group.map(\.id)), serviceType: instance.serviceType)
            } catch {
                // Keep this server's rows; another server's may still have gone.
            }
        }
    }

    private func removeBlocklistRows(matching ids: Set<String>, serviceType: ArrServiceType) {
        switch serviceType {
        case .sonarr: sonarrBlocklist.removeAll { ids.contains($0.id) }
        case .radarr: radarrBlocklist.removeAll { ids.contains($0.id) }
        case .prowlarr, .bazarr: break
        }
    }

    func removeImportListExclusion(_ item: ArrInstanced<ArrImportListExclusion>) async {
        guard let client = sharedClient(for: item.instance) else { return }
        do {
            try await client.deleteImportListExclusion(id: item.value.id)
            removeExclusionRows(matching: [item.id], serviceType: item.instance.serviceType)
        } catch {
            // Deletion failed, keep the row.
        }
    }

    /// Clears a selection spanning any combination of servers. Exclusions have no
    /// bulk endpoint, so each row is deleted individually and only the ones that
    /// actually succeeded are removed locally.
    func clearImportListExclusions(_ items: [ArrInstanced<ArrImportListExclusion>]) async {
        for (instance, group) in Dictionary(grouping: items, by: \.instance) {
            guard let client = sharedClient(for: instance) else { continue }
            let deleted = await withTaskGroup(of: String?.self) { taskGroup in
                for row in group {
                    taskGroup.addTask {
                        do {
                            try await client.deleteImportListExclusion(id: row.value.id)
                            return row.id
                        } catch {
                            return nil
                        }
                    }
                }
                var successful: Set<String> = []
                for await result in taskGroup {
                    if let id = result { successful.insert(id) }
                }
                return successful
            }
            removeExclusionRows(matching: deleted, serviceType: instance.serviceType)
        }
    }

    private func removeExclusionRows(matching ids: Set<String>, serviceType: ArrServiceType) {
        switch serviceType {
        case .sonarr: sonarrImportListExclusions.removeAll { ids.contains($0.id) }
        case .radarr: radarrImportListExclusions.removeAll { ids.contains($0.id) }
        case .prowlarr, .bazarr: break
        }
    }

    private func fetchHealth<C: SharedArrClient>(_ client: C?) async -> [ArrHealthCheck] {
        guard let client else { return [] }
        return (try? await client.getHealth()) ?? []
    }

    private func fetchBlocklist<C: SharedArrClient>(
        _ client: C?,
        serviceName: String
    ) async -> (items: [ArrBlocklistItem], error: String?) {
        guard let client else { return ([], nil) }
        do {
            return (try await client.getBlocklist().records ?? [], nil)
        } catch {
            return ([], "\(serviceName): \(error.localizedDescription)")
        }
    }

    private func fetchImportListExclusions<C: SharedArrClient>(
        _ client: C?,
        serviceName: String
    ) async -> (items: [ArrImportListExclusion], error: String?) {
        guard let client else { return ([], nil) }
        do {
            var allItems: [ArrImportListExclusion] = []
            var page = 1
            let pageSize = 100

            while true {
                let response = try await client.getImportListExclusions(page: page, pageSize: pageSize)
                let records = response.records ?? []
                allItems.append(contentsOf: records)

                // Check if we've fetched all pages
                if records.count < pageSize {
                    break
                }
                page += 1
            }

            return (allItems, nil)
        } catch {
            return ([], "\(serviceName): \(error.localizedDescription)")
        }
    }

    private func applyConfigurationUpdate<C: SharedArrClient>(
        in array: inout [ArrClientEntry<C>],
        id: UUID,
        profiles: [ArrQualityProfile]?,
        folders: [ArrRootFolder]?,
        tags: [ArrTag]?,
        error: String?
    ) {
        updateEntry(in: &array, id: id) { entry in
            if let profiles { entry.qualityProfiles = profiles }
            if let folders { entry.rootFolders = folders }
            if let tags { entry.tags = tags }
            entry.connectionError = error
        }
        if let error = error {
            connectionErrors[id.uuidString] = error
        } else {
            connectionErrors.removeValue(forKey: id.uuidString)
        }
    }

    /// Refresh cached configuration data for all connected services.
    func refreshConfiguration() async {
        await refreshConfiguration(snapshots: configurationSnapshots(from: sonarrInstances)) { id, profiles, folders, tags, error in
            applyConfigurationUpdate(in: &sonarrInstances, id: id, profiles: profiles, folders: folders, tags: tags, error: error)
        }
        await refreshConfiguration(snapshots: configurationSnapshots(from: radarrInstances)) { id, profiles, folders, tags, error in
            applyConfigurationUpdate(in: &radarrInstances, id: id, profiles: profiles, folders: folders, tags: tags, error: error)
        }
    }

    // MARK: - Private helpers

    private func setConnecting(_ value: Bool, for serviceType: ArrServiceType, id: UUID) {
        switch serviceType {
        case .sonarr:
            updateEntry(in: &sonarrInstances, id: id) { $0.isConnecting = value }
        case .radarr:
            updateEntry(in: &radarrInstances, id: id) { $0.isConnecting = value }
        case .prowlarr:
            prowlarrIsConnecting = value
        case .bazarr:
            updateEntry(in: &bazarrInstances, id: id) { $0.isConnecting = value }
        }
    }

    // MARK: - Mid-session reachability

    /// How many consecutive transport failures mark a connected instance unreachable.
    ///
    /// Three rather than one because flipping an instance to disconnected is not a
    /// cosmetic change: `pair(_:with:)` filters every fan-out on `isConnected`, so a
    /// disconnected server drops straight out of the blended library, the queue and
    /// the calendar. A single dropped request during a Wi-Fi handover would empty a
    /// library the user was reading. Three consecutive failures against a poller that
    /// is itself backing off is roughly twenty seconds of a server saying nothing at
    /// all, which no longer looks like a blip.
    static let unreachableFailureThreshold = 3

    /// Consecutive transport failures per instance, keyed by profile ID. Kept out of
    /// observation: no view renders a failure count, and it moves on every poll.
    @ObservationIgnored private var instanceTransportFailures: [UUID: Int] = [:]

    /// True when this error means the server never answered, as opposed to answering
    /// with something we did not like.
    ///
    /// The distinction is the whole point of the counter. A 500, a decode failure or
    /// a rejected API key all prove the server is up and talking, so none of them is
    /// evidence of an outage and none should disconnect anything - a wrong API key in
    /// particular would be disconnected and immediately reconnected by the retry loop,
    /// forever, which is the trap `SABnzbdServiceManager.didRejectCredentials` documents.
    /// `HTTPTransport` maps every genuine transport failure through `errorMapper.transport`,
    /// which for Arr is `ArrError.networkError`, and converts cancellation before it
    /// gets there - so this stays a single case check.
    nonisolated static func isTransportFailure(_ error: any Error) -> Bool {
        guard let arrError = error as? ArrError else { return false }
        if case .networkError = arrError { return true }
        return false
    }

    /// Records how one request against a connected instance turned out, and marks the
    /// instance unreachable once it has failed to answer `unreachableFailureThreshold`
    /// times running.
    ///
    /// Cancellation is neither: a view that went away tells us nothing about the
    /// server, so it must not count toward an outage *or* clear one that is underway.
    func recordInstanceOutcome(_ ref: ArrInstanceRef, error: (any Error)?) {
        guard let error else {
            instanceTransportFailures.removeValue(forKey: ref.id)
            return
        }
        if error is CancellationError { return }
        guard Self.isTransportFailure(error) else {
            // The server answered, badly. That is still proof it is there.
            instanceTransportFailures.removeValue(forKey: ref.id)
            return
        }

        let failures = (instanceTransportFailures[ref.id] ?? 0) + 1
        instanceTransportFailures[ref.id] = failures
        guard failures >= Self.unreachableFailureThreshold else { return }
        markInstanceUnreachable(ref, message: error.localizedDescription)
    }

    /// Flips a *connected* instance to disconnected after a run of transport failures,
    /// so the retry scheduler starts trying to get it back and the screens that key off
    /// `isConnected` stop pretending it is there.
    ///
    /// Deliberately lighter than `setError(_:for:id:)`, which is the connect-time
    /// failure path. That one nils `client` and rerolls `clientRevision`, and both
    /// would be wrong here. The client is one that worked until moments ago and will
    /// almost certainly work again once the network returns, and `clientRevision` is
    /// what views watch to throw away screen state that belonged to a previous server -
    /// rerolling it on a transient outage discards scroll position and loaded detail
    /// for a server that has not actually changed. `pair(_:with:)` already gates every
    /// fan-out on `isConnected`, so keeping the client costs nothing while it is down,
    /// and `connectService` replaces it on reconnect anyway.
    ///
    /// Prowlarr and Bazarr are not handled: nothing polls them on a timer, so there is
    /// no periodic signal that could drive this and no honest way to tell a server that
    /// is down from one nobody has asked about.
    private func markInstanceUnreachable(_ ref: ArrInstanceRef, message: String) {
        instanceTransportFailures.removeValue(forKey: ref.id)

        switch ref.serviceType {
        case .sonarr:
            guard sonarrInstances.first(where: { $0.id == ref.id })?.isConnected == true else { return }
            updateEntry(in: &sonarrInstances, id: ref.id) {
                $0.isConnected = false
                $0.connectionError = message
            }
        case .radarr:
            guard radarrInstances.first(where: { $0.id == ref.id })?.isConnected == true else { return }
            updateEntry(in: &radarrInstances, id: ref.id) {
                $0.isConnected = false
                $0.connectionError = message
            }
        case .prowlarr, .bazarr:
            return
        }

        connectionErrors[ref.id.uuidString] = message
    }

    private func setError(_ message: String?, for serviceType: ArrServiceType, id: UUID) {
        switch serviceType {
        case .sonarr:
            updateEntry(in: &sonarrInstances, id: id) {
                $0.client = nil
                $0.clientRevision = UUID()
                $0.connectionError = message
                $0.isConnected = false
            }
        case .radarr:
            updateEntry(in: &radarrInstances, id: id) {
                $0.client = nil
                $0.clientRevision = UUID()
                $0.connectionError = message
                $0.isConnected = false
            }
        case .prowlarr:
            if activeProwlarrProfileID == id {
                prowlarrClient = nil
                prowlarrConnectionError = message
                prowlarrConnected = false
                activeProwlarrProfileID = nil
                prowlarrTags = []
            }
        case .bazarr:
            updateEntry(in: &bazarrInstances, id: id) {
                $0.connectionError = message
                $0.isConnected = false
            }
        }
    }

    private func updateEntry<T: Identifiable>(in array: inout [T], id: T.ID, _ mutate: (inout T) -> Void) {
        guard let idx = array.firstIndex(where: { $0.id == id }) else { return }
        var entry = array[idx]
        mutate(&entry)
        array[idx] = entry
    }

    private func configurationSnapshots<C: SharedArrClient>(from entries: [ArrClientEntry<C>]) -> [(UUID, C)] {
        entries.compactMap { entry in
            guard entry.isConnected, let client = entry.client else { return nil }
            return (entry.id, client)
        }
    }

    private func refreshConfiguration<C: SharedArrClient>(
        snapshots: [(UUID, C)],
        update: (UUID, [ArrQualityProfile]?, [ArrRootFolder]?, [ArrTag]?, String?) -> Void
    ) async {
        for (id, client) in snapshots {
            do {
                async let qp = client.getQualityProfiles()
                async let rf = client.getRootFolders()
                async let t = client.getTags()
                let (profiles, folders, tags) = try await (qp, rf, t)
                update(id, profiles, folders, tags, nil)
            } catch {
                update(id, nil, nil, nil, "Failed to refresh config: \(error.localizedDescription)")
            }
        }
    }

    private func normalizedNotificationWorkerURL(from rawValue: String) throws -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? NotificationConstants.defaultWorkerURL : trimmed

        func isAllowedScheme(_ components: URLComponents) -> Bool {
            guard let scheme = components.scheme?.lowercased() else { return false }
            switch scheme {
            case "https":
                return true
            case "http":
                let host = components.host?.lowercased()
                return host == "localhost" || host == "127.0.0.1"
            default:
                return false
            }
        }

        let withHTTPS = candidate.hasPrefix("//") ? "https:\(candidate)" : "https://\(candidate)"
        let normalizedCandidate = (URLComponents(string: candidate)?.scheme?.isEmpty == false) ? candidate : withHTTPS

        guard let components = URLComponents(string: normalizedCandidate),
              let host = components.host,
              !host.isEmpty,
              isAllowedScheme(components),
              // Return the URL rebuilt from parsed components so the caller always
              // receives a canonical string, not the raw (possibly unclean) input.
              let canonicalURL = components.url?.absoluteString else {
            throw ArrError.invalidURL
        }

        return canonicalURL
    }

    private func notificationClient(for profile: ArrServiceProfile) throws -> any SharedArrClient {
        guard let serviceType = profile.resolvedServiceType else {
            throw ArrError.noServiceConfigured
        }

        switch serviceType {
        case .sonarr:
            guard let client = sonarrInstances.first(where: { $0.id == profile.id })?.client else {
                throw ArrError.noServiceConfigured
            }
            return client
        case .radarr:
            guard let client = radarrInstances.first(where: { $0.id == profile.id })?.client else {
                throw ArrError.noServiceConfigured
            }
            return client
        case .prowlarr:
            guard activeProwlarrProfileID == profile.id, let prowlarrClient else {
                throw ArrError.noServiceConfigured
            }
            return prowlarrClient
        case .bazarr:
            throw ArrError.unsupportedNotificationsService(serviceType.displayName)
        }
    }

    private func notificationName(for profile: ArrServiceProfile) -> String {
        "Trawl (\(profile.displayName))"
    }

    private func notificationPayload(
        existing: ArrNotification?,
        profile: ArrServiceProfile,
        pushURL: String,
        deviceToken: String
    ) -> ArrNotification {
        let serviceType = profile.resolvedServiceType
        let isSonarr = serviceType == .sonarr
        let isRadarr = serviceType == .radarr
        let isProwlarr = serviceType == .prowlarr

        return ArrNotification(
            id: existing?.id,
            name: notificationName(for: profile),
            onGrab: isProwlarr ? nil : (existing?.onGrab ?? true),
            onDownload: isProwlarr ? nil : (existing?.onDownload ?? true),
            onUpgrade: isProwlarr ? nil : (existing?.onUpgrade ?? true),
            onRename: isProwlarr ? nil : (existing?.onRename ?? true),
            onHealthIssue: existing?.onHealthIssue ?? true,
            onApplicationUpdate: existing?.onApplicationUpdate ?? true,
            onSeriesAdd: isSonarr ? (existing?.onSeriesAdd ?? false) : nil,
            onSeriesDelete: isSonarr ? (existing?.onSeriesDelete ?? false) : nil,
            onEpisodeFileDelete: isSonarr ? (existing?.onEpisodeFileDelete ?? false) : nil,
            onEpisodeFileDeleteForUpgrade: isSonarr ? (existing?.onEpisodeFileDeleteForUpgrade ?? false) : nil,
            onMovieAdded: isRadarr ? (existing?.onMovieAdded ?? false) : nil,
            onMovieDelete: isRadarr ? (existing?.onMovieDelete ?? false) : nil,
            onMovieFileDelete: isRadarr ? (existing?.onMovieFileDelete ?? false) : nil,
            onMovieFileDeleteForUpgrade: isRadarr ? (existing?.onMovieFileDeleteForUpgrade ?? false) : nil,
            includeHealthWarnings: existing?.includeHealthWarnings ?? true,
            implementation: "Webhook",
            configContract: "WebhookSettings",
            fields: notificationFields(
                pushURL: pushURL,
                deviceToken: deviceToken,
                serviceType: serviceType,
                sourceName: Self.notificationSourceName(for: profile)
            ),
            tags: existing?.tags ?? []
        )
    }

    private func notificationFields(
        pushURL: String,
        deviceToken: String,
        serviceType: ArrServiceType?,
        sourceName: String?
    ) -> [ArrNotificationField] {
        if serviceType == .prowlarr {
            // Prowlarr's webhook UI offers username and password rather than custom
            // headers, so there is nowhere to put the source name. Its pushes fall
            // back to the `instanceName` in the payload, which is enough: Prowlarr
            // only sends system events, and nobody runs two of it.
            return [
                ArrNotificationField(name: "url", value: .string(pushURL)),
                ArrNotificationField(name: "method", value: .number(1)), // 1 = POST
                ArrNotificationField(name: "username", value: .string("trawl")),
                ArrNotificationField(name: "password", value: .string(deviceToken))
            ]
        }

        var headers: [JSONValue] = [
            .object([
                "Key": .string("X-Trawl-Token"),
                "Value": .string(deviceToken)
            ])
        ]
        if let sourceName {
            headers.append(.object([
                "Key": .string("X-Trawl-Source"),
                "Value": .string(sourceName)
            ]))
        }

        return [
            ArrNotificationField(name: "url", value: .string(pushURL)),
            ArrNotificationField(name: "method", value: .number(1)), // 1 = POST
            ArrNotificationField(name: "headers", value: .array(headers))
        ]
    }

    /// The label the push worker prints on this server's notifications, so
    /// "Download Complete" says *which* server finished it.
    ///
    /// The Arrs send their own `instanceName`, but it is "Radarr" or "Sonarr" on
    /// every install unless the person renamed it inside the Arr itself — so an
    /// HD and a 4K Radarr report the same name and their pushes are
    /// indistinguishable. The profile name is the one they already chose here, and
    /// it is the same name the webhook is registered under in the Arr.
    ///
    /// Returns nil when nothing sendable is left, in which case the webhook carries
    /// no source header and the worker falls back to `instanceName`.
    static func notificationSourceName(for profile: ArrServiceProfile) -> String? {
        // The Arrs forward header values to the worker verbatim, and a header value
        // outside printable ASCII makes the request unsendable — an emoji in a server
        // name would silently break every push from it, not just its label.
        let sendable = profile.displayName.unicodeScalars
            .map { (32...126).contains($0.value) ? Character($0) : " " }
        let collapsed = String(sendable)
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(48))
    }

    private func pushNotificationURL(from workerURL: String) throws -> String {
        let normalizedWorkerURL = try normalizedNotificationWorkerURL(from: workerURL)
        var components = URLComponents(string: normalizedWorkerURL)

        var pathParts = components?.path.split(separator: "/").map(String.init) ?? []
        if pathParts.last?.lowercased() == "push" {
            pathParts.removeLast()
        }
        pathParts.append("push")
        components?.path = "/" + pathParts.joined(separator: "/")

        guard let pushURL = components?.url?.absoluteString else {
            throw ArrError.invalidURL
        }

        return pushURL
    }

    private func trawlNotificationMatches(
        _ notification: ArrNotification,
        pushURL: String,
        deviceToken: String,
        serviceType: ArrServiceType?,
        sourceName: String?
    ) -> Bool {
        let urlMatches: Bool = {
            guard case .string(let url) = notification.fields.first(where: { $0.name == "url" })?.value else { return false }
            return normalizedNotificationComparisonURL(url) == normalizedNotificationComparisonURL(pushURL)
        }()
        let methodMatches: Bool = {
            guard let methodValue = notification.fields.first(where: { $0.name == "method" })?.value else { return true }
            switch methodValue {
            case .number(let method):
                return method == 1
            case .string(let method):
                let normalized = method.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return normalized == "1" || normalized == "post"
            default:
                return false
            }
        }()
        let tokenMatches: Bool = {
            if serviceType == .prowlarr {
                return prowlarrAuthMatches(notification, deviceToken: deviceToken)
            }

            if case .array = notification.fields.first(where: { $0.name == "headers" })?.value {
                return notificationHeaderValue(in: notification, forKey: "X-Trawl-Token") == deviceToken
            }

            guard case .string(let password) = notification.fields.first(where: { $0.name == "password" })?.value else { return false }
            return password == deviceToken
        }()
        // A webhook saved before the source header existed, or one saved under the
        // server's old name, still pushes — it just cannot say which server it came
        // from. That is a webhook needing an update, not a configured one.
        let sourceMatches: Bool = {
            guard serviceType != .prowlarr else { return true }
            return notificationHeaderValue(in: notification, forKey: "X-Trawl-Source") == sourceName
        }()
        return urlMatches && methodMatches && tokenMatches && sourceMatches
    }

    /// Reads one of the webhook's custom headers. Some Arr versions round-trip the
    /// key/value pair capitalised and some lowercase it, so both spellings count.
    private func notificationHeaderValue(in notification: ArrNotification, forKey key: String) -> String? {
        guard case .array(let headers) = notification.fields.first(where: { $0.name == "headers" })?.value else {
            return nil
        }

        for headerValue in headers {
            guard case .object(let header) = headerValue else { continue }

            let storedKey: String? = {
                if case .string(let value) = header["Key"] { return value }
                if case .string(let value) = header["key"] { return value }
                return nil
            }()
            guard storedKey?.caseInsensitiveCompare(key) == .orderedSame else { continue }

            if case .string(let value) = header["Value"] { return value }
            if case .string(let value) = header["value"] { return value }
            return nil
        }

        return nil
    }

    private func prowlarrAuthMatches(_ notification: ArrNotification, deviceToken: String) -> Bool {
        guard case .string(let username) = notification.fields.first(where: { $0.name == "username" })?.value,
              username.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("trawl") == .orderedSame else {
            return false
        }

        guard case .string(let password) = notification.fields.first(where: { $0.name == "password" })?.value else {
            return false
        }

        // Prowlarr masks saved webhook passwords, so masked or missing values must be rewritten.
        let normalizedPassword = password.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedDeviceToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return !normalizedPassword.isEmpty && normalizedPassword == normalizedDeviceToken
    }

    private func normalizedNotificationComparisonURL(_ rawValue: String) -> String {
        guard var components = URLComponents(string: rawValue) else {
            return rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if components.path.count > 1, components.path.hasSuffix("/") {
            components.path.removeLast()
        }

        return components.url?.absoluteString ?? rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

#if DEBUG
extension ArrServiceManager {
    enum PreviewState {
        case allConfigured
        case sonarrOnly
        case radarrOnly
        case noneConfigured
        case sonarrConnecting
        case sonarrConnectionError(String)
        /// A Default + 4K Radarr pair. The only state in which server-choice UI
        /// renders at all: with one server every picker, badge and scope bar
        /// deliberately hides itself, so a single-instance preview cannot show
        /// whether that UI is right.
        case radarrPair
        /// The Sonarr equivalent.
        case sonarrPair
    }

    static func preview(_ state: PreviewState = .allConfigured) -> ArrServiceManager {
        let manager = ArrServiceManager()
        switch state {
        case .allConfigured:
            manager.installPreviewSonarr(connected: true)
            manager.installPreviewRadarr(connected: true)
            manager.installPreviewProwlarr(connected: true)
            manager.installPreviewBazarr(connected: true)
        case .sonarrOnly:
            manager.installPreviewSonarr(connected: true)
        case .radarrOnly:
            manager.installPreviewRadarr(connected: true)
        case .noneConfigured:
            break
        case .sonarrConnecting:
            manager.installPreviewSonarr(connected: false, isConnecting: true)
        case .sonarrConnectionError(let msg):
            manager.installPreviewSonarr(connected: false, error: msg)
        case .radarrPair:
            manager.installPreviewRadarrPair()
        case .sonarrPair:
            manager.installPreviewSonarrPair()
        }
        return manager
    }

    /// Two connected Radarrs, one per tier, each with its *own* quality profiles
    /// and root folders - not the same list twice. A preview that gave both
    /// servers identical settings would render correctly whether or not the code
    /// scopes them per server, which is the bug worth seeing.
    fileprivate func installPreviewRadarrPair() {
        let (hd, uhd) = Self.previewTierProfiles(named: "Radarr", serviceType: .radarr)
        radarrInstances = [
            Self.previewRadarrEntry(id: hd.id, displayName: hd.displayName, tier: .hd),
            Self.previewRadarrEntry(id: uhd.id, displayName: uhd.displayName, tier: .uhd)
        ]
        storedProfiles.append(contentsOf: [hd, uhd])
        activeRadarrProfileID = hd.id
    }

    fileprivate func installPreviewSonarrPair() {
        let (hd, uhd) = Self.previewTierProfiles(named: "Sonarr", serviceType: .sonarr)
        sonarrInstances = [
            Self.previewSonarrEntry(id: hd.id, displayName: hd.displayName, tier: .hd),
            Self.previewSonarrEntry(id: uhd.id, displayName: uhd.displayName, tier: .uhd)
        ]
        storedProfiles.append(contentsOf: [hd, uhd])
        activeSonarrProfileID = hd.id
    }

    private static func previewTierProfiles(
        named name: String,
        serviceType: ArrServiceType
    ) -> (ArrServiceProfile, ArrServiceProfile) {
        (
            ArrServiceProfile(displayName: name, hostURL: "http://127.0.0.1:7878", serviceType: serviceType, qualityTier: .hd),
            ArrServiceProfile(displayName: "\(name) 4K", hostURL: "http://127.0.0.1:7879", serviceType: serviceType, qualityTier: .uhd)
        )
    }

    private static func previewRadarrEntry(id: UUID, displayName: String, tier: ArrQualityTier) -> RadarrClientEntry {
        var entry = RadarrClientEntry(id: id, displayName: displayName)
        entry.client = .preview()
        entry.isConnected = true
        entry.qualityProfiles = ArrQualityProfile.previewTierList(tier)
        entry.rootFolders = ArrRootFolder.previewTierList(tier)
        entry.tags = ArrTag.previewList
        return entry
    }

    private static func previewSonarrEntry(id: UUID, displayName: String, tier: ArrQualityTier) -> SonarrClientEntry {
        var entry = SonarrClientEntry(id: id, displayName: displayName)
        entry.client = .preview()
        entry.isConnected = true
        entry.qualityProfiles = ArrQualityProfile.previewTierList(tier)
        entry.rootFolders = ArrRootFolder.previewTierList(tier)
        entry.tags = ArrTag.previewList
        return entry
    }

    fileprivate func installPreviewSonarr(connected: Bool, isConnecting: Bool = false, error: String? = nil) {
        let id = UUID()
        var entry = SonarrClientEntry(id: id, displayName: "Sonarr (preview)")
        entry.client = connected ? .preview() : nil
        entry.isConnected = connected
        entry.isConnecting = isConnecting
        entry.connectionError = error
        entry.qualityProfiles = ArrQualityProfile.previewList
        entry.rootFolders = ArrRootFolder.previewList
        entry.tags = ArrTag.previewList
        sonarrInstances = [entry]
        activeSonarrProfileID = id
    }

    fileprivate func installPreviewRadarr(connected: Bool, isConnecting: Bool = false, error: String? = nil) {
        let id = UUID()
        var entry = RadarrClientEntry(id: id, displayName: "Radarr (preview)")
        entry.client = connected ? .preview() : nil
        entry.isConnected = connected
        entry.isConnecting = isConnecting
        entry.connectionError = error
        entry.qualityProfiles = ArrQualityProfile.previewList
        entry.rootFolders = ArrRootFolder.previewList
        entry.tags = ArrTag.previewList
        radarrInstances = [entry]
        activeRadarrProfileID = id
    }

    fileprivate func installPreviewProwlarr(connected: Bool) {
        prowlarrClient = connected ? .preview() : nil
        prowlarrConnected = connected
        activeProwlarrProfileID = UUID()
    }

    fileprivate func installPreviewBazarr(connected: Bool) {
        let id = UUID()
        var entry = BazarrClientEntry(id: id, displayName: "Bazarr (preview)")
        entry.client = connected ? .preview() : nil
        entry.isConnected = connected
        bazarrInstances = [entry]
        activeBazarrProfileID = id
    }
}
#endif

/// One service's slice of a queue refresh.
private nonisolated struct ArrQueueSnapshot: Sendable {
    let queue: [ArrQueueItem]
    let history: [ArrHistoryRecord]
    let error: String?

    static let empty = ArrQueueSnapshot(queue: [], history: [], error: nil)
}


// MARK: - Automatic searches

/// What an automatic search was asked to find.
nonisolated enum ArrAutomaticSearchScope: Hashable, Sendable {
    case movie(instanceID: UUID?, movieID: Int)
    case season(instanceID: UUID?, seriesID: Int, seasonNumber: Int)
}

nonisolated enum ArrAutomaticSearchPhase: Sendable, Equatable {
    /// Sent, and the queue is being watched for a result.
    case searching
    /// A new queue item appeared for the scope.
    case found
    /// The checks ran out with nothing new in the queue.
    case noResults
}

extension ArrServiceManager {
    /// Sends the search and watches the queue for a result. A search already
    /// running for the scope is left alone rather than sent twice.
    @discardableResult
    func startAutomaticSearch(_ scope: ArrAutomaticSearchScope, title: String) -> Task<Void, Never>? {
        guard automaticSearches[scope] != .searching else { return nil }
        automaticSearchTasks[scope]?.cancel()
        let baseline = queueItemIDs(matching: scope)
        automaticSearches[scope] = .searching
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runAutomaticSearch(scope, title: title, baseline: baseline)
        }
        automaticSearchTasks[scope] = task
        return task
    }

    /// Forgets a finished search's outcome, so the screen offers the search again
    /// next time. A search still running is kept.
    func dismissFinishedAutomaticSearch(_ scope: ArrAutomaticSearchScope) {
        guard let phase = automaticSearches[scope], phase != .searching else { return }
        automaticSearches[scope] = nil
    }

    private func runAutomaticSearch(_ scope: ArrAutomaticSearchScope, title: String, baseline: Set<Int>) async {
        do {
            try await sendAutomaticSearch(scope)
        } catch {
            automaticSearches[scope] = nil
            InAppNotificationCenter.shared.showError(title: "Search Failed", message: error.localizedDescription)
            return
        }
        // Silent: the screen's own card says the search is running.
        InAppNotificationCenter.shared.logSilently(
            title: "Search Queued",
            message: "\(title) was sent to \(scope.serviceName) for automatic search."
        )

        for _ in 0..<automaticSearchChecks {
            try? await Task.sleep(for: automaticSearchCheckInterval)
            guard !Task.isCancelled else { return }
            await refreshQueues()
            if !queueItemIDs(matching: scope).subtracting(baseline).isEmpty {
                automaticSearches[scope] = .found
                return
            }
        }
        guard !Task.isCancelled else { return }
        automaticSearches[scope] = .noResults
    }

    private func sendAutomaticSearch(_ scope: ArrAutomaticSearchScope) async throws {
        switch scope {
        case .movie(let instanceID, let movieID):
            guard let client = instanceID.flatMap({ radarrClient(for: $0) }) ?? radarrClient else {
                throw ArrServiceError.clientNotAvailable
            }
            _ = try await client.searchMovie(movieIds: [movieID])
        case .season(let instanceID, let seriesID, let seasonNumber):
            guard let client = instanceID.flatMap({ sonarrClient(for: $0) }) ?? sonarrClient else {
                throw ArrServiceError.clientNotAvailable
            }
            _ = try await client.searchSeason(seriesId: seriesID, seasonNumber: seasonNumber)
        }
    }

    /// Queue rows that belong to the scope, on its instance when it names one.
    func queueItemIDs(matching scope: ArrAutomaticSearchScope) -> Set<Int> {
        switch scope {
        case .movie(let instanceID, let movieID):
            Set(radarrQueue.filter {
                $0.value.movieId == movieID && (instanceID == nil || $0.instance.id == instanceID)
            }.map(\.value.id))
        case .season(let instanceID, let seriesID, let seasonNumber):
            Set(sonarrQueue.filter {
                $0.value.seriesId == seriesID && $0.value.seasonNumber == seasonNumber
                    && (instanceID == nil || $0.instance.id == instanceID)
            }.map(\.value.id))
        }
    }
}

private extension ArrAutomaticSearchScope {
    var serviceName: String {
        switch self {
        case .movie: "Radarr"
        case .season: "Sonarr"
        }
    }
}


// MARK: - Backup work

nonisolated enum ArrBackupWork: Sendable, Equatable {
    case creating
    case uploading
}

extension ArrServiceManager {
    /// The backup client for an instance: Sonarr, Radarr and Prowlarr share one
    /// shape; Bazarr has its own.
    func backupClient(for instance: ArrInstanceRef) -> (any SharedArrClient)? {
        switch instance.serviceType {
        case .sonarr, .radarr, .prowlarr: sharedClient(for: instance)
        case .bazarr: activeBazarrEntry?.client
        }
    }

    /// Asks the server for a new backup. One piece of work per server at a time.
    @discardableResult
    func createBackup(on instance: ArrInstanceRef) -> Task<Void, Never>? {
        guard backupWork[instance.id] == nil, let client = backupClient(for: instance) else { return nil }
        backupWork[instance.id] = .creating
        return Task { [weak self] in
            guard let self else { return }
            do {
                try await client.createBackup()
                try? await Task.sleep(for: backupSettleDelay)
            } catch {
                InAppNotificationCenter.shared.showError(title: "Backup Failed", message: error.localizedDescription)
            }
            finishBackupWork(on: instance)
        }
    }

    /// Uploads a backup file and asks the server to restore from it.
    @discardableResult
    func uploadBackup(from url: URL, to instance: ArrInstanceRef) -> Task<Void, Never>? {
        guard backupWork[instance.id] == nil, let client = backupClient(for: instance) else { return nil }
        backupWork[instance.id] = .uploading
        let label = scopeLabel(for: instance)
        return Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    return try Data(contentsOf: url)
                }.value
                try await client.uploadBackup(data: data, filename: url.lastPathComponent)
                InAppNotificationCenter.shared.showSuccess(
                    title: "Restore Started",
                    message: "\(label) is restoring from the uploaded backup."
                )
                try? await Task.sleep(for: backupSettleDelay)
            } catch {
                InAppNotificationCenter.shared.showError(title: "Upload Failed", message: error.localizedDescription)
            }
            finishBackupWork(on: instance)
        }
    }

    private func finishBackupWork(on instance: ArrInstanceRef) {
        backupWork[instance.id] = nil
        backupRevision &+= 1
    }
}
