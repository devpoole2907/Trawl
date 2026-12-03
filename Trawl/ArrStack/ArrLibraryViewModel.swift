import Foundation
import Observation
import SwiftUI

// MARK: - Library-client contract

/// A paged "wanted / missing" response. Both Sonarr and Radarr return the same
/// shape but with different record types.
protocol ArrWantedPageResponse: Sendable {
    associatedtype Record: Sendable
    var records: [Record]? { get }
    var page: Int? { get }
    var totalRecords: Int? { get }
}

/// Capability set the Sonarr / Radarr library view-model needs from its API client.
/// Lets us share queue, history, updates, lookup-search, wanted/missing, and
/// grab/install/RSS operations on a single intermediate base class.
protocol ArrLibraryAPIClient: SharedArrClient {
    associatedtype LibraryItem: Identifiable & Sendable where LibraryItem.ID == Int
    associatedtype WantedRecord: Sendable & ArrInstanceScoped
    associatedtype WantedPage: ArrWantedPageResponse where WantedPage.Record == WantedRecord

    static var serviceType: ArrServiceType { get }

    /// The shared, instance-keyed cache this client's library lives in. Routing
    /// every load through it is what stops the Series/Movies tabs, Search, and
    /// Seerr's cast-credit navigation each pulling the full library separately.
    @MainActor
    static func libraryCache(in manager: ArrServiceManager) -> ArrLibraryCache<LibraryItem>

    /// Every visible instance's library, as one flat union stamped with the
    /// server each item came from.
    @MainActor
    static func loadLibraryUnion(in manager: ArrServiceManager, maxAge: TimeInterval) async throws -> [LibraryItem]

    /// What is already cached for every visible instance, without any network
    /// access. Used to seed a list on appear.
    @MainActor
    static func cachedLibraryUnion(in manager: ArrServiceManager) -> [LibraryItem]

    func getLibraryItems() async throws -> [LibraryItem]
    func lookup(term: String) async throws -> [LibraryItem]
    func wantedPage(_ kind: ArrWantedKind, page: Int, pageSize: Int) async throws -> WantedPage
    func searchAllMissing() async throws -> ArrCommand
    func searchAllCutoffUnmet() async throws -> ArrCommand
    func refreshLibrary() async throws -> ArrCommand
    func rssSync() async throws -> ArrCommand
    func installUpdate() async throws -> ArrCommand
    func grabRelease(_ release: ArrRelease) async throws
    func deleteLibraryItem(id: Int, deleteFiles: Bool) async throws
}

/// Lets a library item be matched against the Jellyfin library by provider ID
/// or title/year fallback.
protocol JellyfinMatchable: Sendable {
    static var jellyfinIncludeItemTypes: [String] { get }
    static var jellyfinNumericProviderKeys: [String] { get }
    var jellyfinMatchTitle: String { get }
    var jellyfinMatchYear: Int? { get }
    var jellyfinNumericProviderId: Int? { get }
    var jellyfinImdbProviderId: String? { get }
}

@MainActor
class ArrLibraryViewModel<Item: Identifiable, Client: SharedArrClient> where Item.ID == Int {
    var items: [Item] = [] {
        didSet { libraryRevision &+= 1 }
    }
    /// Moves whenever the library is replaced. Lets a screen memoise work derived
    /// from `items` without inventing its own change test - see `mergedEntries()`.
    private(set) var libraryRevision: Int = 0
    var isLoading = false
    var error: String?

    private(set) var history: [ArrHistoryRecord] = []
    private(set) var isLoadingHistory: Bool = false
    private(set) var historyTotalRecords: Int = 0
    private var historyLoader = PaginatedLoader<ArrHistoryRecord>(pageSize: 20)

    /// Library view models can survive an in-place profile edit. When a resolver
    /// is supplied it is the only source of truth, so a same-ID reconnect cannot
    /// leave the view model bound to the previous host or API key - and a failed
    /// reconnect, which leaves no client at all, resolves to `nil` instead of
    /// falling back to the client this view model was born with.
    private let storedClient: Client?
    private let clientProvider: (@MainActor () -> Client?)?
    private var isDetachedFromClient = false

    var client: Client? {
        guard !isDetachedFromClient else { return nil }
        if let clientProvider { return clientProvider() }
        return storedClient
    }

    /// Previews build their view models against a preview service manager that
    /// still vends a client. Detaching guarantees a preview body issues no
    /// requests while it renders its injected fixture data.
    func detachClientForPreview() {
        isDetachedFromClient = true
    }
    var serviceManager: ArrServiceManager

    init(
        serviceManager: ArrServiceManager,
        client: Client?,
        clientProvider: (@MainActor () -> Client?)? = nil
    ) {
        self.serviceManager = serviceManager
        self.storedClient = client
        self.clientProvider = clientProvider
    }

    @discardableResult
    func performLoad<T>(_ work: (Client) async throws -> T) async -> T? {
        guard let client else { return nil }
        isLoading = true
        error = nil
        defer { isLoading = false }

        do {
            return try await work(client)
        } catch is CancellationError {
            return nil
        } catch {
            captureAndNotify(error, title: "Load Failed")
            return nil
        }
    }

    func capture(_ failure: Error, notificationTitle: String? = nil) {
        error = failure.localizedDescription
        if let notificationTitle {
            ArrOperationFeedback.showFailure(title: notificationTitle, message: failure.localizedDescription)
        }
    }

    func captureAndNotify(_ failure: Error, title: String) {
        capture(failure, notificationTitle: title)
    }

    func notifySuccess(title: String, message: String) {
        error = nil
        ArrOperationFeedback.showSuccess(title: title, message: message)
    }

    func setLibraryItems(_ items: [Item]) {
        self.items = items
    }

    func refreshConfiguration() async {
        await serviceManager.refreshConfiguration()
    }

    func afterMutation(reload: () async -> Void, refreshCalendar: Bool = true) async {
        await reload()
        if refreshCalendar {
            await serviceManager.calendarViewModel.refresh()
        }
    }

    var canLoadMoreHistory: Bool { history.count < historyTotalRecords }

    /// Every connected instance of this view model's service, in configured
    /// order. Overridden by the Sonarr and Radarr view models; the base returns
    /// nothing, so Bazarr and Prowlarr - which have no instance pair - keep
    /// falling back to their single bound client.
    var routedInstances: [(ref: ArrInstanceRef, client: Client)] { [] }

    /// Resolves an explicitly named server independently of the library visibility
    /// filter. Subclasses with multiple instances override this to consult the
    /// service manager directly. Returning nil must fail closed: an ID intended
    /// for one server must never fall through to the active server.
    func client(forExplicitInstanceID instanceID: UUID) -> Client? {
        routedInstances.first { $0.ref.id == instanceID }?.client
    }

    /// History for one server.
    ///
    /// Unlike the queue this is not merged, because its only caller wants the
    /// history of one episode on one server. Both servers number their episodes
    /// from the same sequence, so a union filtered by episode ID would attribute
    /// the 4K server's grabs to the HD copy. `instanceID` names the server that
    /// owns the item being shown; nil keeps the pre-pair behaviour of reading the
    /// bound client.
    func loadHistory(page: Int = 1, instanceID: UUID? = nil) async {
        let resolvedClient: Client?
        if let instanceID {
            resolvedClient = client(forExplicitInstanceID: instanceID)
        } else {
            resolvedClient = client
        }
        guard let client = resolvedClient else {
            captureAndNotify(ArrServiceError.clientNotAvailable, title: "History Load Failed")
            return
        }
        guard !isLoadingHistory else { return }
        isLoadingHistory = true
        defer { isLoadingHistory = false }

        do {
            let historyPageResult = try await client.getHistory(page: page, pageSize: historyLoader.pageSize)
            let records = historyPageResult.records ?? []

            if page == 1 {
                historyLoader.replace(
                    with: records,
                    page: historyPageResult.page ?? page,
                    totalRecords: historyPageResult.totalRecords
                )
            } else {
                historyLoader.append(
                    records,
                    page: historyPageResult.page ?? page,
                    totalRecords: historyPageResult.totalRecords
                )
            }

            history = historyLoader.items
            historyTotalRecords = historyLoader.totalRecords
        } catch is CancellationError {
            return
        } catch {
            captureAndNotify(error, title: "History Load Failed")
        }
    }

    func loadNextHistoryPage() async {
        guard !isLoadingHistory && canLoadMoreHistory else { return }
        await loadHistory(page: historyLoader.page + 1)
    }
}

struct PaginatedLoader<Item> {
    private(set) var page = 1
    let pageSize: Int
    private(set) var totalRecords = 0
    private(set) var items: [Item] = []

    init(pageSize: Int = 20) {
        self.pageSize = pageSize
    }

    var canLoadMore: Bool {
        items.count < totalRecords
    }

    mutating func reset() {
        page = 1
        totalRecords = 0
        items = []
    }

    mutating func replace(with records: [Item], page: Int = 1, totalRecords: Int? = nil) {
        self.items = records
        self.page = page
        self.totalRecords = totalRecords ?? records.count
    }

    mutating func append(_ records: [Item], page: Int, totalRecords: Int? = nil) {
        items.append(contentsOf: records)
        self.page = page
        self.totalRecords = totalRecords ?? items.count
    }
}

struct StreamingSearchTracker<Result> {
    private(set) var token: UUID?

    mutating func begin() -> UUID {
        let token = UUID()
        self.token = token
        return token
    }

    mutating func cancel() {
        token = nil
    }

    func isCurrent(_ token: UUID) -> Bool {
        self.token == token
    }

    func stream(_ items: [Result], token: UUID, onAppend: @MainActor @Sendable (Result) -> Void) async {
        for item in items {
            guard !Task.isCancelled && isCurrent(token) else { break }
            await MainActor.run {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    onAppend(item)
                }
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
    }
}

// MARK: - Media library view model (Sonarr / Radarr shared base)

/// Shared queue / history / updates / lookup-search / wanted-missing / Jellyfin-match
/// behaviour for the Sonarr & Radarr view-models. Bazarr and Prowlarr keep using
/// `ArrLibraryViewModel` directly because they don't have library items in the
/// same sense.
@MainActor
@Observable
class ArrMediaLibraryViewModel<
    Client: ArrLibraryAPIClient,
    Filter: RawRepresentable & CaseIterable & Identifiable & Hashable,
    Sort: RawRepresentable & CaseIterable & Identifiable & Hashable
>: ArrLibraryViewModel<Client.LibraryItem, Client>, ArrMediaListViewModel
where Client.LibraryItem: JellyfinMatchable, Client.LibraryItem: Equatable,
      Client.LibraryItem: ArrMergeableLibraryItem,
      Filter.RawValue == String, Sort.RawValue == String {
    typealias LibraryItem = Client.LibraryItem
    typealias WantedRecord = Client.WantedRecord
    typealias Item = LibraryItem

    /// The library merged into one entry per title, cached on `libraryRevision`.
    ///
    /// A detail screen resolves its subject through this. `entry` is read ~35 times
    /// in one body pass - by `movie`, `actionCopy`, `instanceRefs`, `isInLibrary`,
    /// `serverChoices`, `fileLoadKey` and the rest - and each read used to merge and
    /// group the *entire* library to find one title. On device that measured 78ms of
    /// `mergedByTitle` inside 94ms of `entry.getter` across a 28-second session.
    ///
    /// `libraryRevision` is read on every call, hit or miss, so a caller stays
    /// subscribed and a library reload still invalidates it.
    func mergedEntries() -> [ArrLibraryEntry<Item>] {
        let revision = libraryRevision
        if mergedEntriesRevision == revision { return cachedMergedEntries }
        let merged = items.mergedByTitle()
        cachedMergedEntries = merged
        mergedEntriesRevision = revision
        return merged
    }

    @ObservationIgnored private var cachedMergedEntries: [ArrLibraryEntry<Item>] = []
    @ObservationIgnored private var mergedEntriesRevision: Int = -1

    // List State
    var searchText: String = "" { didSet { rebuildFilteredItems() } }
    var selectedFilter: Filter { didSet { rebuildFilteredItems() } }
    var sortOrder: Sort { didSet { rebuildFilteredItems() } }
    var filteredItems: [ArrLibraryEntry<LibraryItem>] = []

    // Queue - fanned out across every visible instance, each row keeping the
    // server it came from so a removal can be routed back to it.
    private(set) var queueRecords: [ArrInstanced<ArrQueueItem>] = []
    var queue: [ArrQueueItem] { queueRecords.map(\.value) }

    // Updates
    private(set) var availableUpdates: [ArrUpdateInfo] = []
    private(set) var isLoadingUpdates: Bool = false

    // Lookup-based add-new search
    private(set) var searchResults: [LibraryItem] = []
    private(set) var isSearching: Bool = false
    @ObservationIgnored private var searchTracker = StreamingSearchTracker<LibraryItem>()

    // Wanted (Missing or Cutoff Unmet)
    private(set) var wantedKind: ArrWantedKind = .missing
    @ObservationIgnored private var wantedLoadGeneration = 0
    private(set) var wantedRecords: [WantedRecord] = []
    private(set) var isLoadingWanted: Bool = false
    private(set) var wantedTotalRecords: Int = 0
    /// One paginator per server. A single page number has no meaning across two
    /// servers' wanted lists - page 2 of the union is not page 2 of either - so
    /// each instance is paged independently and the results concatenated in
    /// configured order.
    @ObservationIgnored private var wantedLoaders: [UUID: PaginatedLoader<WantedRecord>] = [:]
    @ObservationIgnored private var wantedLoader = PaginatedLoader<WantedRecord>(pageSize: 20)

    // Jellyfin library presence cache
    @ObservationIgnored let jellyfinManager: JellyfinServiceManager?
    @ObservationIgnored private var jellyfinLibraryItems: [JellyfinLibraryItem] = []

    private let defaultSort: Sort

    var isNonDefaultSortOrder: Bool { sortOrder != defaultSort }

    init(
        serviceManager: ArrServiceManager,
        client: Client?,
        clientProvider: (@MainActor () -> Client?)? = nil,
        jellyfinManager: JellyfinServiceManager? = nil,
        defaultFilter: Filter,
        defaultSort: Sort
    ) {
        self.selectedFilter = defaultFilter
        self.sortOrder = defaultSort
        self.defaultSort = defaultSort
        self.jellyfinManager = jellyfinManager
        super.init(
            serviceManager: serviceManager,
            client: client,
            clientProvider: clientProvider
        )
    }

    func refreshFilters() {
        rebuildFilteredItems()
    }

    /// Merges the flat union into one row per title, then filters and sorts those
    /// rows.
    ///
    /// Filtering is "any copy matches", applied to the row rather than to each
    /// copy. A film that is downloaded on the HD server and missing on the 4K one
    /// belongs in both the Downloaded and the Missing list, and in each it keeps
    /// both copies - so its badges stay honest about where it actually lives
    /// instead of implying it exists only on the server that matched.
    /// `filter`, `searchText` and `sort` default to this list's own state. The
    /// iPhone Library tab's combined list passes its own, so it can read both
    /// libraries without moving the Series or Movies list's filter or search.
    func makeFilteredEntries(
        from items: [LibraryItem],
        filter: Filter? = nil,
        searchText: String? = nil,
        sort: Sort? = nil,
        matchesSearch: (LibraryItem, String) -> Bool,
        matchesFilter: (LibraryItem, Filter) -> Bool,
        areInIncreasingOrder: (ArrLibraryEntry<LibraryItem>, ArrLibraryEntry<LibraryItem>, Sort) -> Bool
    ) -> [ArrLibraryEntry<LibraryItem>] {
        FilterSortPipeline.apply(
            items: items.mergedByTitle(),
            filter: filter ?? selectedFilter,
            searchText: searchText ?? self.searchText,
            sort: sort ?? sortOrder,
            matchesSearch: { entry, query in entry.copies.contains { matchesSearch($0, query) } },
            matchesFilter: { entry, filter in entry.copies.contains { matchesFilter($0, filter) } },
            areInIncreasingOrder: areInIncreasingOrder
        )
    }

    /// Override hook
    func rebuildFilteredItems() {}

    /// Override hook
    func toggleMonitored(_ item: Item) async {}

    var nounSingular: String { "" }
    var nounPlural: String { "" }

    func deleteItem(id: Int, deleteFiles: Bool) async {
        await deleteItem(id: id, deleteFiles: deleteFiles, noun: nounSingular)
    }

    func deleteItems(ids: Set<Int>, deleteFiles: Bool) async {
        await deleteItems(ids: ids, deleteFiles: deleteFiles, nounSingular: nounSingular, nounPlural: nounPlural)
    }

    /// Override hook - routes each copy to the server that holds it.
    func deleteEntries(_ entries: [ArrLibraryEntry<LibraryItem>], deleteFiles: Bool) async {}

    /// Override hook - flips every copy so a merged row can't end up half
    /// monitored.
    func toggleMonitoredAcrossInstances(_ entry: ArrLibraryEntry<LibraryItem>) async {
        for copy in entry.copies {
            await toggleMonitored(copy)
        }
    }

    // MARK: - Library

    /// Loads the library through `ArrServiceManager`'s shared cache.
    ///
    /// `maxAge` of 0 - the default - always refetches, which is what every
    /// mutation-driven caller (delete, monitor toggle, add, edit) needs. Appear-time
    /// callers pass `ArrLibraryCachePolicy.appearMaxAge` so switching tabs or popping a
    /// detail view reuses what's already loaded instead of re-downloading the whole
    /// library. Concurrent callers share a single request either way.
    /// Loads the blended library: every visible instance's items, as one union.
    ///
    /// This deliberately does not read "the active client". A list fed from one
    /// instance is the behaviour the merged library replaces - it would show only
    /// half of an HD/4K pair while claiming to be the whole library.
    func loadLibraryItems(maxAge: TimeInterval = 0) async {
        isLoading = true
        error = nil
        defer { isLoading = false }

        do {
            let loadedItems = try await Client.loadLibraryUnion(in: serviceManager, maxAge: maxAge)
            setLibraryItems(loadedItems)
            onLibraryLoaded()
        } catch is CancellationError {
            return
        } catch {
            captureAndNotify(error, title: "Load Failed")
        }
    }

    /// Seeds this view model from the shared cache without any network access.
    /// Returns false when nothing has been cached for the active instance yet.
    @discardableResult
    func adoptCachedLibraryItems() -> Bool {
        let cached = Client.cachedLibraryUnion(in: serviceManager)
        guard !cached.isEmpty else { return false }
        setLibraryItems(cached)
        onLibraryLoaded()
        return true
    }

    /// Override hook
    func onLibraryLoaded() {}

    /// Runs a library-wide command on every server behind this view model.
    ///
    /// "Refresh all", "check for new releases" and "search all missing" are claims
    /// about *the library*, and the library is the union of the pair. Sending one
    /// of them to the active client alone does half the job and then reports that
    /// it did all of it - the silent half-failure this whole feature exists to
    /// prevent. Servers are tried independently: one being down is a reason to
    /// name it, not to abandon the command on the other.
    ///
    /// Returns the servers the command actually reached. Throws only when it
    /// reached none, so the caller's error path still fires for a total failure.
    @discardableResult
    private func broadcast(_ work: (Client) async throws -> Void) async throws -> [ArrInstanceRef] {
        let instances = routedInstances
        guard !instances.isEmpty else {
            // Unpaired service, or a preview view model: one client, no provenance.
            guard let client else { throw ArrServiceError.clientNotAvailable }
            try await work(client)
            return []
        }

        var reached: [ArrInstanceRef] = []
        var failures: [String] = []
        var firstError: Error?
        for (ref, client) in instances {
            do {
                try await work(client)
                reached.append(ref)
            } catch {
                if firstError == nil { firstError = error }
                failures.append("\(serviceManager.scopeLabel(for: ref)): \(error.localizedDescription)")
            }
        }

        if reached.isEmpty, let firstError { throw firstError }
        if !failures.isEmpty {
            // Partial success still has to name the server that missed out,
            // otherwise the command looks like it covered the whole library.
            ArrOperationFeedback.showFailure(
                title: "Not Sent Everywhere",
                message: failures.joined(separator: "\n")
            )
        }
        return reached
    }

    /// Names the servers a command reached, for a confirmation that does not
    /// overclaim: "sent to Sonarr 4K" when only one of the pair took it.
    private func reachedSuffix(_ refs: [ArrInstanceRef]) -> String {
        guard refs.count > 1 || (refs.count == 1 && serviceManager.showsInstanceProvenance(for: refs[0].serviceType)) else {
            return ""
        }
        return " Sent to \(refs.map { serviceManager.scopeLabel(for: $0) }.formatted(.list(type: .and)))."
    }

    func refreshLibrary() async throws {
        let reached = try await broadcast { _ = try await $0.refreshLibrary() }
        ArrOperationFeedback.showSuccess(
            title: "Refresh Started",
            message: "Library refresh command sent.\(reachedSuffix(reached))"
        )
        // Re-fetch after a brief delay for the refresh command to process
        try? await Task.sleep(for: .seconds(2))
        await loadLibraryItems()
    }

    func rssSync() async throws {
        let reached = try await broadcast { _ = try await $0.rssSync() }
        ArrOperationFeedback.showSuccess(
            title: "RSS Sync",
            message: "Sync command sent.\(reachedSuffix(reached))"
        )
    }

    func searchAllMissing(noun: String) async throws {
        let reached = try await broadcast { _ = try await $0.searchAllMissing() }
        ArrOperationFeedback.showSuccess(
            title: "Search Started",
            message: "Searching for all missing \(noun).\(reachedSuffix(reached))"
        )
    }

    /// Asks every visible server to search for better releases of what it has
    /// below its profile's cutoff.
    func searchAllCutoffUnmet(noun: String) async throws {
        let reached = try await broadcast { _ = try await $0.searchAllCutoffUnmet() }
        ArrOperationFeedback.showSuccess(
            title: "Search Started",
            message: "Searching for upgrades to \(noun) below their cutoff.\(reachedSuffix(reached))"
        )
    }

    func deleteItem(id: Int, deleteFiles: Bool, noun: String) async {
        guard let client else { return }
        do {
            try await client.deleteLibraryItem(id: id, deleteFiles: deleteFiles)
            items.removeAll { $0.id == id }
            await afterMutation(reload: { await loadLibraryItems() })
            ArrOperationFeedback.showSuccess(title: "Deleted", message: noun.capitalized)
        } catch {
            captureAndNotify(error, title: "Delete Failed")
        }
    }

    func deleteItems(ids: Set<Int>, deleteFiles: Bool, nounSingular: String, nounPlural: String) async {
        let idsToDelete = ids.sorted()
        guard !idsToDelete.isEmpty else { return }
        guard let client else {
            captureAndNotify(ArrServiceError.clientNotAvailable, title: "Delete Failed")
            return
        }

        var deletedIDs = Set<Int>()
        var failures: [String] = []

        for id in idsToDelete {
            do {
                try await client.deleteLibraryItem(id: id, deleteFiles: deleteFiles)
                deletedIDs.insert(id)
            } catch {
                failures.append("\(id): \(error.localizedDescription)")
            }
        }

        if !deletedIDs.isEmpty {
            items.removeAll { deletedIDs.contains($0.id) }
            await afterMutation(reload: { await loadLibraryItems() })
            ArrOperationFeedback.showSuccess(
                title: "Deleted",
                message: Self.bulkDeleteSuccessMessage(count: deletedIDs.count, singular: nounSingular, plural: nounPlural)
            )
        }

        if !failures.isEmpty {
            ArrOperationFeedback.showFailure(
                title: "Delete Failed",
                message: Self.bulkDeleteFailureMessage(failures, singular: nounSingular, plural: nounPlural)
            )
        }
    }

    // MARK: - Queue

    func loadQueue() async {
        let instances = routedInstances
        guard !instances.isEmpty else {
            // No instance identity available: a preview view model, or a service
            // that isn't paired. Load the bound client and leave provenance nil.
            guard let client else { return }
            do {
                let page = try await client.getQueue(page: 1, pageSize: 250)
                queueRecords = (page.records ?? []).map {
                    ArrInstanced($0, on: unpairedInstanceRef, elementID: String($0.id))
                }
            } catch {
                self.error = error.localizedDescription
            }
            return
        }

        var records: [ArrInstanced<ArrQueueItem>] = []
        var firstError: String?
        for (ref, client) in instances {
            do {
                let page = try await client.getQueue(page: 1, pageSize: 250)
                records += (page.records ?? []).instanced(on: ref)
            } catch {
                if firstError == nil { firstError = error.localizedDescription }
            }
        }
        queueRecords = records
        // A failure on one server is not a failure of the queue; only report when
        // nothing at all came back.
        self.error = records.isEmpty ? firstError : nil
    }

    /// Identity stand-in for a view model with no instance pair behind it.
    private var unpairedInstanceRef: ArrInstanceRef {
        ArrInstanceRef(
            id: UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)),
            serviceType: .prowlarr,
            displayName: "",
            tier: .hd
        )
    }

    /// Removes a queue row from the server that actually holds it.
    @discardableResult
    func removeQueueItem(id: Int, instanceID: UUID? = nil, blocklist: Bool = false) async -> Bool {
        let record = queueRecords.first {
            $0.value.id == id && (instanceID == nil || $0.instance.id == instanceID)
        }
        // A caller that knows the server must never fall through to another
        // server with the same queue ID.
        guard instanceID == nil || record != nil else { return false }
        let routed = record
            .flatMap { row in routedInstances.first { $0.ref.id == row.instance.id }?.client }
        guard let client = routed ?? client else { return false }
        do {
            try await client.deleteQueueItem(id: id, blocklist: blocklist)
            if let record {
                queueRecords.removeAll { $0.id == record.id }
            } else {
                queueRecords.removeAll { $0.value.id == id }
            }
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    // MARK: - Updates

    func checkForUpdates() async {
        guard let client else { return }
        isLoadingUpdates = true
        defer { isLoadingUpdates = false }
        do {
            availableUpdates = try await client.getUpdates()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func installUpdate() async throws {
        guard let client else { throw ArrServiceError.clientNotAvailable }
        _ = try await client.installUpdate()
        ArrOperationFeedback.showSuccess(title: "Update Started", message: "Application update command sent.")
    }

    // MARK: - Release grab

    /// `instanceID` names the server that produced the release, and it is not
    /// optional context. Sonarr and Radarr hold the results of an interactive
    /// search in a per-process cache and will only accept a grab for a guid they
    /// themselves handed out, so posting a 4K server's release to the active
    /// server fails with "Couldn't find requested release in cache". Resolution
    /// fails closed: a named server that isn't reachable is an error rather than
    /// a silent grab onto whichever server happens to be active.
    func grabRelease(_ release: ArrRelease, instanceID: UUID? = nil) async -> Bool {
        let client: Client?
        if let instanceID {
            client = self.client(forExplicitInstanceID: instanceID)
        } else {
            client = self.client
        }
        guard let client else {
            capture(ArrServiceError.clientNotAvailable, notificationTitle: "Grab Failed")
            return false
        }
        error = nil
        do {
            try await client.grabRelease(release)
            // The server has the release, which is the only answer the release
            // sheet is waiting on. Choosing a banner reads the server's
            // notification setup and the queue reload walks every server in turn;
            // awaited here, they kept the Download button spinning for seconds
            // after the grab had already gone through.
            Task { [weak self] in
                guard let self else { return }
                if await self.expectsReleaseGrabWebhook() {
                    // A webhook-driven "Grabbed" push will arrive seconds later and show its own
                    // banner - log this one silently to avoid a duplicate.
                    InAppNotificationCenter.shared.logSilently(title: "Release Sent", message: release.title ?? "Release")
                } else {
                    ArrOperationFeedback.showSuccess(title: "Grabbed", message: release.title ?? "Release")
                }
                await self.loadQueue()
            }
            return true
        } catch {
            capture(error, notificationTitle: "Grab Failed")
            return false
        }
    }

    private func expectsReleaseGrabWebhook() async -> Bool {
        #if os(iOS)
        guard let profile = serviceManager.resolvedProfile(for: Client.serviceType, allowErroredFallback: false),
              serviceManager.isConnected(Client.serviceType, profileID: profile.id),
              let token = await NotificationService.shared.deviceToken,
              !token.isEmpty else {
            return false
        }

        do {
            return try await serviceManager.trawlNotificationSendsGrab(
                for: profile,
                workerURL: NotificationService.shared.workerURL,
                deviceToken: token
            )
        } catch {
            return false
        }
        #else
        return false
        #endif
    }

    // MARK: - Lookup (add-new search)

    func performLookup(term: String) async {
        guard let client, !term.isEmpty else {
            isSearching = false
            searchResults = []
            searchTracker.cancel()
            return
        }

        let requestToken = searchTracker.begin()
        isSearching = true
        searchResults = []
        error = nil

        do {
            let results = try await client.lookup(term: term)
            guard !Task.isCancelled else { return }
            guard searchTracker.isCurrent(requestToken) else { return }

            await searchTracker.stream(results, token: requestToken) { item in
                self.searchResults.append(item)
            }

            if !Task.isCancelled && searchTracker.isCurrent(requestToken) {
                isSearching = false
            }
        } catch is CancellationError {
            if searchTracker.isCurrent(requestToken) {
                isSearching = false
            }
            return
        } catch {
            guard !Task.isCancelled else { return }
            guard searchTracker.isCurrent(requestToken) else { return }
            self.error = error.localizedDescription
            searchResults = []
            isSearching = false
        }
    }

    func clearSearchResults() {
        searchResults = []
        error = nil
        isSearching = false
        searchTracker.cancel()
    }

    // MARK: - Wanted

    var canLoadMoreWanted: Bool { wantedRecords.count < wantedTotalRecords }

    /// Switches between the Missing and Cutoff Unmet lists. The old list is
    /// cleared at once, so its rows never sit under the other list's title, and
    /// a page of the old list still in flight is dropped when it lands.
    func showWanted(_ kind: ArrWantedKind) async {
        guard kind != wantedKind else { return }
        wantedKind = kind
        wantedLoadGeneration += 1
        wantedLoaders = [:]
        wantedLoader = PaginatedLoader<WantedRecord>(pageSize: wantedLoader.pageSize)
        wantedRecords = []
        wantedTotalRecords = 0
        isLoadingWanted = false
        await loadWanted()
    }

    /// The wanted list across every visible server.
    ///
    /// Records stay per-server rather than merging by title: "missing in 4K" and
    /// "missing in HD" are two different jobs with two different searches, and
    /// collapsing them would hide exactly the gap an HD/4K pair is set up to
    /// expose. Each record is stamped so its row can name the server and its
    /// search can be routed there.
    func loadWanted() async {
        guard !isLoadingWanted else { return }
        let kind = wantedKind
        let generation = wantedLoadGeneration
        let instances = routedInstances
        guard !instances.isEmpty else {
            guard let client else { return }
            isLoadingWanted = true
            error = nil
            do {
                let page = try await client.wantedPage(kind, page: 1, pageSize: wantedLoader.pageSize)
                guard generation == wantedLoadGeneration else { return }
                wantedLoader.replace(
                    with: page.records ?? [],
                    page: page.page ?? 1,
                    totalRecords: page.totalRecords
                )
                wantedRecords = wantedLoader.items
                wantedTotalRecords = wantedLoader.totalRecords
            } catch {
                guard generation == wantedLoadGeneration else { return }
                self.error = error.localizedDescription
            }
            isLoadingWanted = false
            return
        }

        isLoadingWanted = true
        error = nil

        var loaders: [UUID: PaginatedLoader<WantedRecord>] = [:]
        var firstError: String?
        for (ref, client) in instances {
            var loader = PaginatedLoader<WantedRecord>(pageSize: wantedLoader.pageSize)
            do {
                let page = try await client.wantedPage(kind, page: 1, pageSize: loader.pageSize)
                loader.replace(
                    with: (page.records ?? []).stamped(with: ref.id),
                    page: page.page ?? 1,
                    totalRecords: page.totalRecords
                )
            } catch {
                if firstError == nil { firstError = error.localizedDescription }
            }
            loaders[ref.id] = loader
        }
        guard generation == wantedLoadGeneration else { return }
        isLoadingWanted = false
        wantedLoaders = loaders
        applyWantedLoaders(order: instances.map(\.ref.id))
        // One server failing leaves the other's wanted list on screen.
        if wantedRecords.isEmpty { self.error = firstError }
    }

    func loadMoreWanted() async {
        guard !isLoadingWanted && canLoadMoreWanted else { return }
        let kind = wantedKind
        let generation = wantedLoadGeneration
        let instances = routedInstances
        guard !instances.isEmpty else {
            guard let client else { return }
            isLoadingWanted = true
            let nextPage = wantedLoader.page + 1
            do {
                let page = try await client.wantedPage(kind, page: nextPage, pageSize: wantedLoader.pageSize)
                guard generation == wantedLoadGeneration else { return }
                wantedLoader.append(
                    page.records ?? [],
                    page: page.page ?? nextPage,
                    totalRecords: page.totalRecords
                )
                wantedRecords = wantedLoader.items
                wantedTotalRecords = wantedLoader.totalRecords
            } catch {
                guard generation == wantedLoadGeneration else { return }
                self.error = error.localizedDescription
            }
            isLoadingWanted = false
            return
        }

        isLoadingWanted = true

        var loaders = wantedLoaders
        var lastError: String?
        for (ref, client) in instances {
            guard var loader = loaders[ref.id],
                  loader.items.count < loader.totalRecords else { continue }
            let nextPage = loader.page + 1
            do {
                let page = try await client.wantedPage(kind, page: nextPage, pageSize: loader.pageSize)
                loader.append(
                    (page.records ?? []).stamped(with: ref.id),
                    page: page.page ?? nextPage,
                    totalRecords: page.totalRecords
                )
                loaders[ref.id] = loader
            } catch {
                lastError = error.localizedDescription
            }
        }
        guard generation == wantedLoadGeneration else { return }
        isLoadingWanted = false
        wantedLoaders = loaders
        if let lastError { self.error = lastError }
        applyWantedLoaders(order: instances.map(\.ref.id))
    }

    private func applyWantedLoaders(order: [UUID]) {
        wantedRecords = order.flatMap { wantedLoaders[$0]?.items ?? [] }
        wantedTotalRecords = order.reduce(0) { $0 + (wantedLoaders[$1]?.totalRecords ?? 0) }
    }

    // MARK: - Jellyfin library matching

    func refreshJellyfinLibraryCache() async {
        guard let client = jellyfinManager?.activeClient else {
            jellyfinLibraryItems = []
            onJellyfinLibraryCacheChanged()
            return
        }
        do {
            jellyfinLibraryItems = try await client.getAllLibraryItems(includeItemTypes: LibraryItem.jellyfinIncludeItemTypes)
            onJellyfinLibraryCacheChanged()
        } catch {
            jellyfinLibraryItems = []
            onJellyfinLibraryCacheChanged()
        }
    }

    /// Override hook - subclasses invalidate their filtered cache when the
    /// Jellyfin presence cache changes.
    func onJellyfinLibraryCacheChanged() {}

    func isInJellyfinLibrary(_ item: LibraryItem) -> Bool {
        guard !jellyfinLibraryItems.isEmpty else { return false }
        let title = item.jellyfinMatchTitle
        let year = item.jellyfinMatchYear
        let numericId = item.jellyfinNumericProviderId
        let imdbId = item.jellyfinImdbProviderId

        for jelly in jellyfinLibraryItems {
            if let numericId,
               Self.matchesNumericProvider(jelly, keys: LibraryItem.jellyfinNumericProviderKeys, id: numericId) {
                return true
            }
            if let imdbId,
               Self.matchesStringProvider(jelly, keys: ["Imdb", "IMDb", "IMDB"], id: imdbId) {
                return true
            }
            if Self.titleYearFallbackMatches(jelly, title: title, year: year) { return true }
        }
        return false
    }

    private static func matchesNumericProvider(_ item: JellyfinLibraryItem, keys: [String], id: Int) -> Bool {
        guard let value = item.providerID(for: keys) else { return false }
        return value.trimmingCharacters(in: .whitespacesAndNewlines) == String(id)
    }

    private static func matchesStringProvider(_ item: JellyfinLibraryItem, keys: [String], id: String) -> Bool {
        guard !id.isEmpty, let value = item.providerID(for: keys) else { return false }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(id) == .orderedSame
    }

    private static func titleYearFallbackMatches(_ item: JellyfinLibraryItem, title: String, year: Int?) -> Bool {
        guard normalizedTitle(item.name) == normalizedTitle(title) else { return false }
        guard let year else { return true }
        return item.productionYear == nil || item.productionYear == year
    }

    private static func normalizedTitle(_ value: String?) -> String {
        (value ?? "")
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined()
    }

    // MARK: - Bulk delete copy helpers

    static func bulkDeleteSuccessMessage(count: Int, singular: String, plural: String) -> String {
        count == 1 ? "1 \(singular) removed." : "\(count) \(plural) removed."
    }

    static func bulkDeleteFailureMessage(_ failures: [String], singular: String, plural: String) -> String {
        let itemLabel = failures.count == 1 ? singular : plural
        let visibleFailures = failures.prefix(3).joined(separator: "\n")
        let remainingCount = failures.count - min(failures.count, 3)
        let remainingMessage = remainingCount > 0 ? "\n…and \(remainingCount) more failed." : ""
        return "\(failures.count) \(itemLabel) failed:\n\(visibleFailures)\(remainingMessage)"
    }
}

/// Common interface for Sonarr and Radarr view models to drive the generic list view.
@MainActor
protocol ArrMediaListViewModel: AnyObject, Sendable {
    associatedtype Item: Identifiable & JellyfinMatchable & Equatable & ArrMergeableLibraryItem where Item.ID == Int
    associatedtype Filter: RawRepresentable & CaseIterable & Identifiable & Hashable where Filter.RawValue == String
    associatedtype Sort: RawRepresentable & CaseIterable & Identifiable & Hashable where Sort.RawValue == String

    /// The list's unit is a merged entry - one title, every server's copy of it -
    /// not a raw library item. `items` keeps the flat union underneath for
    /// anything that needs per-server truth.
    var filteredItems: [ArrLibraryEntry<Item>] { get }
    var searchText: String { get set }
    var selectedFilter: Filter { get set }
    var sortOrder: Sort { get set }
    var isNonDefaultSortOrder: Bool { get }
    var isLoading: Bool { get }
    var items: [Item] { get }
    var queue: [ArrQueueItem] { get }

    func loadLibraryItems(maxAge: TimeInterval) async
    @discardableResult func adoptCachedLibraryItems() -> Bool
    func loadQueue() async
    func refreshLibrary() async throws
    func rssSync() async throws
    func searchAllMissing(noun: String) async throws
    func searchAllCutoffUnmet(noun: String) async throws
    func deleteItem(id: Int, deleteFiles: Bool) async
    func deleteItems(ids: Set<Int>, deleteFiles: Bool) async
    func toggleMonitored(_ item: Item) async
    /// Deletes every server's copy of each selected title. A merged row stands for
    /// the title, so deleting it from the blended library means deleting it
    /// everywhere - leaving the 4K copy behind after deleting the HD one would
    /// leave the row on screen and look like the delete failed.
    func deleteEntries(_ entries: [ArrLibraryEntry<Item>], deleteFiles: Bool) async
    /// Flips monitoring on every server's copy, so the merged row's state stays
    /// coherent instead of the two servers drifting apart.
    func toggleMonitoredAcrossInstances(_ entry: ArrLibraryEntry<Item>) async
    func refreshFilters()
    func refreshJellyfinLibraryCache() async
    func rebuildFilteredItems()
}

extension ArrMediaListViewModel {
    /// Forced refetch. Default arguments aren't visible through a protocol, so
    /// generic callers need this to spell the common case.
    func loadLibraryItems() async {
        await loadLibraryItems(maxAge: 0)
    }
}

// MARK: - Wanted-page conformances
// Live here (Trawl-only target) because `ArrWantedPageResponse` isn't compiled
// into the widget / share extensions.

extension SonarrWantedPage: ArrWantedPageResponse {}
extension RadarrWantedPage: ArrWantedPageResponse {}

// MARK: - API-client conformances

extension SonarrAPIClient: ArrLibraryAPIClient {
    typealias LibraryItem = SonarrSeries
    typealias WantedRecord = SonarrEpisode
    typealias WantedPage = SonarrWantedPage

    static var serviceType: ArrServiceType { .sonarr }

    @MainActor
    static func libraryCache(in manager: ArrServiceManager) -> ArrLibraryCache<SonarrSeries> {
        manager.seriesLibrary
    }

    @MainActor
    static func loadLibraryUnion(in manager: ArrServiceManager, maxAge: TimeInterval) async throws -> [SonarrSeries] {
        try await manager.loadSeriesUnion(maxAge: maxAge)
    }

    @MainActor
    static func cachedLibraryUnion(in manager: ArrServiceManager) -> [SonarrSeries] {
        manager.cachedSeriesUnion
    }

    func getLibraryItems() async throws -> [SonarrSeries] {
        try await getSeries()
    }

    func lookup(term: String) async throws -> [SonarrSeries] {
        try await lookupSeries(term: term)
    }

    func wantedPage(_ kind: ArrWantedKind, page: Int, pageSize: Int) async throws -> SonarrWantedPage {
        try await getWanted(kind, page: page, pageSize: pageSize)
    }

    func refreshLibrary() async throws -> ArrCommand {
        try await refreshSeries()
    }

    func deleteLibraryItem(id: Int, deleteFiles: Bool) async throws {
        try await deleteSeries(id: id, deleteFiles: deleteFiles)
    }
}

extension RadarrAPIClient: ArrLibraryAPIClient {
    typealias LibraryItem = RadarrMovie
    typealias WantedRecord = RadarrMovie
    typealias WantedPage = RadarrWantedPage

    static var serviceType: ArrServiceType { .radarr }

    @MainActor
    static func libraryCache(in manager: ArrServiceManager) -> ArrLibraryCache<RadarrMovie> {
        manager.movieLibrary
    }

    @MainActor
    static func loadLibraryUnion(in manager: ArrServiceManager, maxAge: TimeInterval) async throws -> [RadarrMovie] {
        try await manager.loadMovieUnion(maxAge: maxAge)
    }

    @MainActor
    static func cachedLibraryUnion(in manager: ArrServiceManager) -> [RadarrMovie] {
        manager.cachedMovieUnion
    }

    func getLibraryItems() async throws -> [RadarrMovie] {
        try await getMovies()
    }

    func lookup(term: String) async throws -> [RadarrMovie] {
        try await lookupMovie(term: term)
    }

    func wantedPage(_ kind: ArrWantedKind, page: Int, pageSize: Int) async throws -> RadarrWantedPage {
        try await getWanted(kind, page: page, pageSize: pageSize)
    }

    func refreshLibrary() async throws -> ArrCommand {
        try await refreshMovie(movieId: nil)
    }

    func deleteLibraryItem(id: Int, deleteFiles: Bool) async throws {
        try await deleteMovie(id: id, deleteFiles: deleteFiles)
    }
}

// MARK: - JellyfinMatchable conformances

extension SonarrSeries: JellyfinMatchable {
    static var jellyfinIncludeItemTypes: [String] { ["Series"] }
    static var jellyfinNumericProviderKeys: [String] { ["Tvdb", "TVDB"] }
    var jellyfinMatchTitle: String { title }
    var jellyfinMatchYear: Int? { year }
    var jellyfinNumericProviderId: Int? { tvdbId }
    var jellyfinImdbProviderId: String? { imdbId }
}

extension RadarrMovie: JellyfinMatchable {
    static var jellyfinIncludeItemTypes: [String] { ["Movie"] }
    static var jellyfinNumericProviderKeys: [String] { ["Tmdb", "TMDb"] }
    var jellyfinMatchTitle: String { title }
    var jellyfinMatchYear: Int? { year }
    var jellyfinNumericProviderId: Int? { tmdbId }
    var jellyfinImdbProviderId: String? { imdbId }
}

#if DEBUG
extension ArrLibraryViewModel {
    func setPreviewHistory(
        _ records: [ArrHistoryRecord],
        totalRecords: Int? = nil,
        isLoading: Bool = false,
        error: String? = nil
    ) {
        history = records
        historyTotalRecords = totalRecords ?? records.count
        isLoadingHistory = isLoading
        self.error = error
    }
}

extension ArrMediaLibraryViewModel {
    func setPreviewWantedRecords(
        _ records: [WantedRecord],
        totalRecords: Int? = nil,
        isLoading: Bool = false,
        error: String? = nil
    ) {
        wantedRecords = records
        wantedTotalRecords = totalRecords ?? records.count
        isLoadingWanted = isLoading
        self.error = error
    }
}
#endif
