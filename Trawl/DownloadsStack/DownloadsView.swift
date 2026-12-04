import SwiftData
import SwiftUI
import TipKit

/// Lets callers outside the Downloads tab steer its segment bar on an
/// already-mounted `DownloadsView`. `initialSection` can only ever be read once,
/// at init, and re-initialising the view with `.id()` would wipe the tab's
/// navigation stack - so the request travels as shared observable state that
/// `DownloadsView` consumes via `.onChange` and then clears.
@Observable
@MainActor
final class DownloadsNavigator {
    /// Set by a caller, cleared by `DownloadsView` once it has been applied.
    var requestedSection: DownloadSection?
    /// A push to perform on arrival - used by More's search results, which link to
    /// tools that now live in this tab.
    var requestedRoute: DownloadsManagementRoute?

    init() {}

    func show(_ section: DownloadSection) {
        requestedSection = section
    }

    func show(_ route: DownloadsManagementRoute) {
        requestedRoute = route
    }
}

/// Which download the split view's detail column is showing.
///
/// The Downloads tab is three lists in one - qBittorrent torrents, SABnzbd jobs and
/// the Arr queues - but every row that opens anything opens one of three screens. So
/// this names the screen rather than the row: an Arr queue row backed by a torrent
/// and that torrent's own row are the same destination, and selecting either should
/// leave the detail column showing the same thing rather than two views of it.
///
/// `arrMedia` is the exception to that pairing, and deliberately so. An import issue
/// is not resolved on the download - it is resolved on the film or series, where Edit,
/// Resolve, Remove and Blocklist live - so an issue row opens the media detail even
/// when a torrent is still sitting behind it. That has to hold on *both* chromes: the
/// compact push and this column disagreeing about what one row opens is a worse bug
/// than the column briefly showing something other than the download.
///
/// Rows that open nothing - history, and an Arr queue row whose download Trawl cannot
/// reach and which names no library item - have no case here, which is what makes them
/// unselectable in this mode.
enum DownloadDetailSelection: Hashable, Sendable {
    case torrent(hash: String)
    case sabJob(id: String, name: String)
    case arrMedia(ArrMediaDestination)
}

/// Everything in the Downloads tab that sits one push below the list: the toolbar
/// overflow destinations, plus the qBittorrent tools that More's search links into.
enum DownloadsManagementRoute: Hashable, Identifiable {
    case clients
    case blocklist
    case torrents
    case transferStats
    case categoriesAndTags
    case rssFeeds

    var id: Self { self }

    /// True for routes that need a configured qBittorrent server to render anything.
    var requiresQBittorrent: Bool {
        switch self {
        case .clients, .blocklist: false
        case .torrents, .transferStats, .categoriesAndTags, .rssFeeds: true
        }
    }
}

struct DownloadsView: View {
    @Environment(ArrServiceManager.self) private var arrServiceManager
    @Environment(SyncService.self) private var syncService
    @Environment(TorrentService.self) private var torrentService
    @Environment(SABnzbdServiceManager.self) private var sabnzbdServiceManager
    @Environment(InAppNotificationCenter.self) private var notificationCenter
    /// Optional so previews and any host that doesn't inject a navigator still work.
    @Environment(DownloadsNavigator.self) private var downloadsNavigator: DownloadsNavigator?
    @Query private var qbittorrentServers: [ServerProfile]
    @Query private var sabnzbdProfiles: [SABnzbdServiceProfile]

    @Environment(\.setTabChromeHidden) private var setTabChromeHidden
    /// Set by the notifications sheet, which hosts Downloads on iPhone. The X is
    /// drawn here, last in this screen's own trailing items: attached from outside,
    /// SwiftUI put it ahead of them, grouped with Add Download.
    @Environment(\.downloadsSheetClose) private var closeSheet
    private let session: DownloadsViewSession
    @Bindable private var viewModel: DownloadsViewModel
    /// The screen's width, which decides the title menu's slot - see `titleMenuPlacement`.
    @State private var titleBarWidth: CGFloat = 0
    @State private var showAddTorrent = false
    /// Issues groups showing every row rather than the first few.
    @State private var expandedIssueCauses: Set<ImportIssueCause> = []
    @State private var showPathMappings = false
    @State private var torrentPendingDeletion: Torrent?
    @State private var sabJobPendingDeletion: SABnzbdJob?
    @State private var backgroundMonitor = SABnzbdBackgroundMonitor.shared
    @State private var queueActionTarget: ArrQueueActionTarget?
    /// A swipe or context-menu removal waiting on its confirmation.
    @State private var queueRemovalAwaitingConfirmation: PendingQueueRemoval?
    /// Arr queue rows whose action is still running, keyed by `ArrQueueActionTarget.id`.
    @State private var queueActionInFlightIDs: Set<String> = []
    /// The series or film a row's "Open …" asked for, pushed on the tab chrome.
    @State private var openedMedia: ArrMediaDestination?
    private let queueSwitchTip = DownloadsQueueSwitchTip()
    /// Drives the title menu's shrink. A `.principal` toolbar item is fixed, so
    /// this stands in for the large-title collapse the system would do for us.
    @State private var isTitleCompact = false
    /// What the visible list can do. One toolbar serves all three destinations, so
    /// the buttons stay put and only their contents flex.
    @State private var chrome = DownloadsListChrome()
    /// Multi-select over the blended list. Rows here are of four different kinds -
    /// a torrent, a SABnzbd job, an *arr queue row, or a history entry - so a batch
    /// action has to dispatch per row rather than call one API.
    ///
    /// Selection is the List's own, not hand-drawn. The earlier version painted its
    /// own `checkmark.circle` into a `Button` per row, which meant re-deriving every
    /// piece of chrome the system already provides - and getting one of them wrong
    /// (a row background that stayed opaque over the gradient) was invisible until
    /// someone looked at it in dark mode.
    @State private var showBatchDeleteConfirm = false
    @State private var alternativeSpeedEnabled = false
    @State private var isUpdatingAlternativeSpeed = false

    /// Set by the split view's content column, so a tap selects instead of pushing.
    /// Nil in the tab chrome, where the row keeps its `NavigationLink`.
    var detailSelection: Binding<DownloadDetailSelection?>?

    init(
        initialSection: DownloadSection = .active,
        detailSelection: Binding<DownloadDetailSelection?>? = nil,
        session: DownloadsViewSession? = nil
    ) {
        self.detailSelection = detailSelection
        let resolvedSession = session ?? DownloadsViewSession(initialSection: initialSection)
        self.session = resolvedSession
        self._viewModel = Bindable(wrappedValue: resolvedSession.viewModel)
    }

    private var selectedSection: DownloadSection {
        get { session.selectedSection }
        nonmutating set { session.selectedSection = newValue }
    }
    private var sortOrder: DownloadSortCriterion {
        get { session.sortOrder }
        nonmutating set { session.sortOrder = newValue }
    }
    private var managementRoute: DownloadsManagementRoute? {
        get { session.managementRoute }
        nonmutating set { session.managementRoute = newValue }
    }
    private var utilitySheetRoute: DownloadsManagementRoute? {
        get { session.utilitySheetRoute }
        nonmutating set { session.utilitySheetRoute = newValue }
    }
    private var titleDestination: DownloadsTitleDestination {
        get { session.titleDestination }
        nonmutating set { session.titleDestination = newValue }
    }
    private var editMode: SelectionMode {
        get { session.editMode }
        nonmutating set { session.editMode = newValue }
    }
    private var selectedRowIDs: Set<String> {
        get { session.selectedRowIDs }
        nonmutating set { session.selectedRowIDs = newValue }
    }

    private var sortOrderBinding: Binding<DownloadSortCriterion> {
        @Bindable var session = session
        return $session.sortOrder
    }

    private var isSearchExpandedBinding: Binding<Bool> {
        @Bindable var session = session
        return $session.isSearchExpanded
    }

    private var managementRouteBinding: Binding<DownloadsManagementRoute?> {
        @Bindable var session = session
        return $session.managementRoute
    }

    private var utilitySheetRouteBinding: Binding<DownloadsManagementRoute?> {
        @Bindable var session = session
        return $session.utilitySheetRoute
    }

    private var selectedRowIDsBinding: Binding<Set<String>> {
        @Bindable var session = session
        return $session.selectedRowIDs
    }

    #if os(iOS)
    /// `EditMode` is unavailable on macOS and this file compiles into TrawlMac, so
    /// the app-wide `SelectionMode` shim holds the state and only iOS bridges it
    /// into the environment. macOS gets `List`'s native click selection instead.
    private var swiftUIEditMode: Binding<EditMode> {
        Binding(
            get: { editMode.isEditing ? .active : .inactive },
            set: { newMode in
                withAnimation { editMode = newMode.isEditing ? .active : .inactive }
            }
        )
    }
    #endif

    /// Applies a pending segment request and clears it, so the same request can
    /// be made again later.
    private func applyRequestedSection(_ requested: DownloadSection?) {
        guard let requested else { return }
        withAnimation {
            selectedSection = isSectionAvailable(requested, in: titleDestination) ? requested : .active
        }
        // A section is a request to see the list, so nothing stays pushed over it.
        managementRoute = nil
        downloadsNavigator?.requestedSection = nil
    }

    /// Applies a pending push and clears it, so the same route can be requested again.
    private func applyRequestedRoute(_ requested: DownloadsManagementRoute?) {
        guard let requested else { return }
        if requested == .torrents {
            // Torrents is one of this tab's own lists now, not a screen to push. More's
            // search still offers it, and selecting the list is what that should mean -
            // pushing a second copy would give the same view two homes, and the pushed
            // one would need navigation chrome that the embedded one must not have.
            if hasQBittorrentServer {
                withAnimation { titleDestination = .torrents }
            } else {
                managementRoute = .clients
            }
        } else {
            managementRoute = requested
        }
        downloadsNavigator?.requestedRoute = nil
    }

    var body: some View {
        // One screen. The title menu changes which downloads are listed - it does
        // not swap in another view. Every earlier attempt embedded SABnzbdManagerView
        // and TorrentListView here, and each brought its own list, chrome, lifecycle
        // and navigation title, so the tab inherited a second of everything: two
        // titles, two subtitles, and a polling task that stopped itself when the list
        // it was attached to went away. Those were symptoms of the same mistake.
        downloadsContent
            .trawlTitleMenuShrinksOnScroll($isTitleCompact)
            .toolbar { titleMenuToolbarItem }
            .toolbar { sharedToolbarContent }
            // Keep all header chrome in one inset, matching Series and Movies.
            // Separate nested insets are not equivalent on macOS: each one becomes
            // another AppKit safe-area layout boundary, and the outer collision
            // banner used to be measured above the toolbar at smaller heights.
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    // A collision is happening now, so it stays above the teaching
                    // tip and the ordinary filtering controls.
                    if let collision = queueDownloadCollisions.first {
                        QueueDownloadCollisionBanner(collision: collision)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                    }
                    if showsTitleMenu {
                        TipView(queueSwitchTip)
                            .tipBackground(.bar)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                    }
                    TrawlSegmentBar(
                        "Downloads",
                        selection: Binding(
                            get: { selectedSection },
                            set: { newSection in
                                withAnimation { selectedSection = newSection }
                            }
                        ),
                        items: visibleSections.map(\.segmentBarItem),
                        searchText: $viewModel.searchText,
                        searchHint: "Search downloads",
                        isSearchExpanded: isSearchExpandedBinding,
                        searchPlacement: .leading
                    )
                }
            }
    }

    /// The title menu replaces the navigation title rather than joining it, so
    /// everything below has to stop drawing one of its own while it is showing.
    ///
    /// It stands down while selecting. Switching lists mid-selection is not on
    /// offer - a scope change clears the selection - so leaving the menu up would
    /// advertise a move that throws the user's work away, and the title is better
    /// spent saying how much is selected.
    private var showsTitleMenu: Bool {
        availableTitleDestinations.count > 1 && !editMode.isEditing
    }

    /// Kept in step with `showsTitleMenu` - the tip's transient rule is that exact
    /// condition, so the popover cannot be anchored to a control that is not drawn.
    private func updateQueueSwitchTipEligibility() {
        DownloadsQueueSwitchTip.isEligible = showsTitleMenu
    }

    /// The title menu's own selection, told apart from the app changing lists by
    /// itself.
    ///
    /// Invalidating the tip on `titleDestination` alone was too broad: More's search
    /// can route to Torrents, which sets the same state without the user ever finding
    /// the menu - and the invalidation is permanent, so the one hint that would have
    /// shown them the menu was spent on a route they took another way. Only a change
    /// that arrives *through* the menu counts as having done the thing.
    private var userChosenTitleDestination: Binding<DownloadsTitleDestination> {
        Binding(
            get: { titleDestination },
            set: { newValue in
                guard newValue != titleDestination else { return }
                titleDestination = newValue
                if !isSectionAvailable(selectedSection, in: newValue) {
                    selectedSection = .active
                }
                queueSwitchTip.invalidate(reason: .actionPerformed)
            }
        )
    }

    /// Where the title menu sits.
    ///
    /// On iOS `.principal` centres it in the navigation bar of the column it belongs to,
    /// which is the whole screen. macOS has one unified toolbar for the entire window,
    /// so `.principal` threw "Downloads / 5 items" across to the window's trailing edge -
    /// above the empty detail pane rather than above the list it counts.
    ///
    /// `.navigation` rather than `platformTopBarLeadingPlacement`, because that helper
    /// resolves to `.automatic` on the Mac and automatic in a split view's content column
    /// settles trailing too - the very place this is moving away from. `.navigation` is
    /// macOS's actual leading group, beside the sidebar toggle.
    /// The principal slot on a narrow bar, the leading slot on a wide one, and the
    /// leading slot beside a detail column. See `TrawlTitleMenu.prefersPrincipalSlot`.
    private var titleMenuPlacement: ToolbarItemPlacement {
        #if os(macOS)
        .navigation
        #else
        titleMenuLeads ? platformTopBarLeadingPlacement : .principal
        #endif
    }

    /// Whether the menu is in the leading slot and so carries its own subtitle and
    /// drops its glass backing. On the Mac that is whenever a detail column is open.
    private var titleMenuLeads: Bool {
        #if os(macOS)
        detailSelection != nil
        #else
        // The folded Duo moves the trailing buttons to a side rail, so the
        // leading slot competes with nothing and `.principal` would centre.
        detailSelection != nil
            || !TrawlTitleMenu<Int, EmptyView>.prefersPrincipalSlot(barWidth: titleBarWidth)
            || CameraCutout.currentScreenSize.map(CameraCutout.isDuoOuterScreen) == true
        #endif
    }

    /// The title doubles as the switch between this tab's three lists.
    ///
    /// Deliberately a `Menu` inside a `ToolbarItem` styled to read as the title,
    /// not `ToolbarTitleMenu`: that modifier does nothing for a large title, which
    /// is the size this reads at. The trade-off is that a menu hidden in a title is
    /// easy to overlook, so it only appears when there is actually somewhere else
    /// to go, and it carries a chevron to say it opens.
    @ToolbarContentBuilder
    private var titleMenuToolbarItem: some ToolbarContent {
        // `showsTitleMenu`, not the raw count: a `.principal` item *replaces* the
        // navigation title, so leaving this in place while selecting would draw
        // the menu over the selection count rather than beside it.
        if showsTitleMenu {
            ToolbarItem(placement: titleMenuPlacement) {
                TrawlTitleMenu(
                    options: availableTitleDestinations.map {
                        TrawlTitleMenuOption(value: $0, title: $0.title, systemImage: $0.systemImage)
                    },
                    selection: userChosenTitleDestination,
                    isCompact: isTitleCompact,
                    subtitle: titleMenuLeads ? navigationSubtitle : nil
                )
            }
            .sharedBackgroundVisibility(titleMenuLeads ? .hidden : .automatic)
        }
    }

    /// The tab's one toolbar.
    ///
    /// Add Download, sort, Select, Client Management and the Blocklist belong to the
    /// tab and never move. What changes with the scope is only which batch actions
    /// the selection offers - a SABnzbd queue cannot be rechecked.
    @ToolbarContentBuilder
    private var sharedToolbarContent: some ToolbarContent {
        if chrome.isSelecting {
            ToolbarItem(placement: platformTopBarLeadingPlacement) {
                Button(chrome.selectAllTitle) { chrome.toggleSelectAll?() }
                    .disabled(chrome.totalCount == 0)
            }

            ToolbarItem(placement: platformTopBarTrailingPlacement) {
                Button("Done") { chrome.endSelecting?() }
            }

            ToolbarItemGroup(placement: platformBottomBarPlacement) {
                if chrome.canPause {
                    Button {
                        chrome.pauseSelected?()
                    } label: {
                        Label("Pause", systemImage: "pause.fill")
                    }
                }

                if chrome.canResume {
                    Button {
                        chrome.resumeSelected?()
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                    }
                }

                if chrome.canRecheck {
                    Button {
                        chrome.recheckSelected?()
                    } label: {
                        Label("Recheck", systemImage: "arrow.clockwise")
                    }
                }

                Button(role: .destructive) {
                    chrome.deleteSelected?()
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .tint(.red)
                .disabled(!chrome.canDelete)
            }
        } else {
            if hasQBittorrentServer || hasSABnzbdServer {
                ToolbarItemGroup(placement: platformTopBarTrailingPlacement) {
                    Button("Add Download", systemImage: "plus") {
                        showAddTorrent = true
                    }
                    .labelStyle(.iconOnly)
                }
                ToolbarSpacer(.flexible, placement: platformTopBarTrailingPlacement)
            }

            ToolbarItemGroup(placement: platformTopBarTrailingPlacement) {
                DownloadSortMenu(selection: sortOrderBinding, defaultSelection: .date)

                Menu {
                    // Selection acts on what is on screen, where the two routes at
                    // the bottom leave it.
                    if chrome.canSelect {
                        Button {
                            chrome.beginSelecting?()
                        } label: {
                            Label("Select", systemImage: "checkmark.circle")
                        }
                        .disabled(chrome.totalCount == 0)
                    }

                    ForEach(chrome.extraActions) { action in
                        if let isOn = action.isOn {
                            Toggle(isOn: Binding(get: { isOn }, set: { _ in action.perform() })) {
                                Label(action.title, systemImage: action.systemImage)
                            }
                            .disabled(!action.isEnabled)
                        } else {
                            Button {
                                action.perform()
                            } label: {
                                Label(action.title, systemImage: action.systemImage)
                            }
                            .disabled(!action.isEnabled)
                        }
                    }

                    Divider()

                    // Download Clients and Blocklist are sidebar rows on regular iPad
                    // and Mac. The client utilities belong in this menu there, where
                    // they can float above the detail column instead of navigating it.
                    if detailSelection != nil {
                        Button("Transfer Stats", systemImage: "chart.line.uptrend.xyaxis") {
                            utilitySheetRoute = .transferStats
                        }
                        .disabled(!hasQBittorrentServer)

                        Button("RSS Feeds", systemImage: "dot.radiowaves.left.and.right") {
                            utilitySheetRoute = .rssFeeds
                        }
                        .disabled(!hasQBittorrentServer)
                    } else {
                        Button("Client Management", systemImage: "server.rack") {
                            managementRoute = .clients
                        }

                        Button("Blocklist", systemImage: "hand.raised.slash.fill") {
                            managementRoute = .blocklist
                        }
                    }
                } label: {
                    Label("Downloads Options", systemImage: "ellipsis")
                }
            }

            if let closeSheet {
                ToolbarSpacer(.fixed, placement: platformTopBarTrailingPlacement)
                ToolbarItem(placement: platformTopBarTrailingPlacement) {
                    Button("Close", systemImage: "xmark", action: closeSheet)
                }
            }
        }
    }

    /// Only the lists this setup actually has a client for.
    private var availableTitleDestinations: [DownloadsTitleDestination] {
        var destinations: [DownloadsTitleDestination] = [.downloads]
        if hasSABnzbdServer { destinations.append(.sabQueue) }
        if hasQBittorrentServer { destinations.append(.torrents) }
        return destinations
    }

    private func isSectionAvailable(
        _ section: DownloadSection,
        in destination: DownloadsTitleDestination
    ) -> Bool {
        guard destination.supports(section) else { return false }
        if section == .history, destination == .downloads {
            return hasSABnzbdServer || hasArrDownloadSource
        }
        return true
    }

    private var downloadsContent: some View {
        content
            // Applied before .safeAreaInset so the RefreshAction stays scoped to the list.
            // Attached after the inset it also propagates into the segment bar, which then
            // becomes pull-to-refreshable itself.
            .refreshable {
                async let arrRefresh: Void = viewModel.refresh(serviceManager: arrServiceManager, retryDisconnected: true)
                async let torrentRefresh: Void = syncService.refreshNow()
                async let sabRefresh: Void = sabnzbdServiceManager.refresh()
                _ = await (arrRefresh, torrentRefresh, sabRefresh)
            }
            .onChange(of: downloadsNavigator?.requestedSection) { _, requested in
                applyRequestedSection(requested)
            }
            .onChange(of: downloadsNavigator?.requestedRoute) { _, requested in
                applyRequestedRoute(requested)
            }
            .onAppear {
                // Catches a request made while this view wasn't mounted yet.
                applyRequestedSection(downloadsNavigator?.requestedSection)
                applyRequestedRoute(downloadsNavigator?.requestedRoute)
            }
            .background(backgroundGradient)
            .navigationTitle(navigationTitleText)
            .navigationSubtitle(showsTitleMenu && titleMenuLeads ? "" : navigationSubtitle)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { titleBarWidth = $0 }
            #if os(iOS)
            // Inline while selecting: a large "3 Selected" would tower over the
            // Select All / Done pair it sits between, and it is a transient count
            // rather than the name of the screen.
            .toolbarTitleDisplayMode(showsTitleMenu || editMode.isEditing ? .inline : .inlineLarge)
            // Selecting takes the screen over: its batch actions live in the bottom
            // bar, which the tab bar and the notification pill would otherwise sit
            // on top of. This is what the torrent list did before it was folded in.
            .toolbarVisibility(editMode.isEditing ? .hidden : .visible, for: .tabBar)
            #endif
            .onChange(of: editMode.isEditing) { _, isEditing in
                setTabChromeHidden(isEditing)
            }
            // A queue that never fills is the symptom; "Sonarr has no download
            // client" is the cause, and this is the screen the user is looking at
            // when they notice.
            //
            .onChange(of: visibleSections) { _, sections in
                // A selected segment normally keeps itself visible while it empties.
                // Scope changes are different: SABnzbd cannot seed, and its successful
                // terminal jobs already live in History, so an incompatible segment
                // falls back to Active instead of leaking into the new destination.
                if !sections.contains(selectedSection) {
                    withAnimation { selectedSection = .active }
                }
            }
            .onChange(of: availableTitleDestinations) { _, destinations in
                guard destinations.contains(titleDestination) else {
                    withAnimation { titleDestination = .downloads }
                    return
                }
                if !titleDestination.supports(selectedSection) {
                    withAnimation { selectedSection = .active }
                }
            }
            .navigationDestination(item: managementRouteBinding) { route in
                managementDestination(route)
            }
            // The long-press "Open South Park" on a download row.
            .navigationDestination(item: $openedMedia) { destination in
                ArrMediaDetailPane(destination: destination)
                    .environment(syncService)
            }
            .sheet(item: utilitySheetRouteBinding) { route in
                NavigationStack {
                    managementDestination(route)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(platformReadOnlySheetDismissTitle) { utilitySheetRoute = nil }
                            }
                        }
                }
                #if os(macOS)
                // A List's fitting height can be just its empty toolbar before it
                // receives data, leaving this utility sheet visibly crushed.
                .frame(minWidth: 720, minHeight: 640)
                #endif
                .presentationDetents([.large])
            }
            .sheet(isPresented: $showAddTorrent) {
                AddTorrentSheet()
                    .environment(syncService)
                    .environment(torrentService)
                    .environment(sabnzbdServiceManager)
            }
            .sheet(isPresented: $showPathMappings) {
                NavigationStack {
                    ArrRemotePathMappingListView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showPathMappings = false }
                            }
                        }
                }
                .environment(arrServiceManager)
                .environment(notificationCenter)
                // Fixing a mapping is what the path group is waiting on, so coming
                // back asks the servers to try those imports again.
                .onDisappear { retryPathGroupAfterMappingChange() }
            }
            .task(id: reloadKey) {
                await viewModel.refresh(serviceManager: arrServiceManager)
                landOnANonEmptySection()
            }
            // One view, one lifecycle. Polling starts when the tab appears and stops
            // when it goes, and changing scope touches neither - the earlier design
            // attached this to whichever list was showing, so switching lists tore
            // down the poll that the next list depended on.
            .task {
                await sabnzbdServiceManager.refresh()
                sabnzbdServiceManager.startPolling()
                viewModel.startPolling(serviceManager: arrServiceManager)
            }
            .task(id: hasQBittorrentServer) {
                guard hasQBittorrentServer else {
                    alternativeSpeedEnabled = false
                    return
                }
                alternativeSpeedEnabled = (try? await torrentService.isAlternativeSpeedEnabled()) ?? false
            }
            .onDisappear {
                sabnzbdServiceManager.stopPolling()
                viewModel.stopPolling(serviceManager: arrServiceManager)
                setTabChromeHidden(false)
            }
            .animation(.snappy, value: titleDestination)
            .animation(.snappy, value: editMode.isEditing)
            // Changing scope changes which rows exist, so a selection made against
            // the previous scope cannot survive it.
            .onChange(of: titleDestination) { _, _ in
                editMode = .inactive
                selectedRowIDs.removeAll()
                publishChrome()
            }
            .onAppear { updateQueueSwitchTipEligibility() }
            .onChange(of: showsTitleMenu) { _, _ in updateQueueSwitchTipEligibility() }
            .onAppear { publishChrome() }
            .onChange(of: publishedChromeSignature) { _, _ in publishChrome() }
            .alert("Delete Torrent?", isPresented: torrentDeletionPresented) {
                Button("Delete and Remove Files", role: .destructive) {
                    deletePendingTorrent(deleteFiles: true)
                }
                Button("Delete Torrent Only", role: .destructive) {
                    deletePendingTorrent(deleteFiles: false)
                }
                Button("Cancel", role: .cancel) { torrentPendingDeletion = nil }
            } message: {
                Text("This action can’t be undone.")
            }
            .alert("Remove Download?", isPresented: sabDeletionPresented) {
                Button("Remove and Delete Files", role: .destructive) {
                    deletePendingSABJob(deleteFiles: true)
                }
                Button("Remove Job Only", role: .destructive) {
                    deletePendingSABJob(deleteFiles: false)
                }
                Button("Cancel", role: .cancel) { sabJobPendingDeletion = nil }
            } message: {
                Text("This action can’t be undone.")
            }
            .confirmationDialog(
                queueRemovalAwaitingConfirmation?.confirmation.title ?? "Remove Download?",
                isPresented: queueRemovalConfirmationPresented,
                titleVisibility: .visible,
                presenting: queueRemovalAwaitingConfirmation
            ) { pending in
                Button(pending.confirmation.confirmLabel, role: .destructive) {
                    queueRemovalAwaitingConfirmation = nil
                    performQueueAction(
                        item: pending.item,
                        source: pending.source,
                        instance: pending.instance,
                        blocklist: pending.blocklist,
                        searchAgain: pending.searchAgain
                    )
                }
                Button("Cancel", role: .cancel) { queueRemovalAwaitingConfirmation = nil }
            } message: { pending in
                Text(pending.confirmation.message)
            }
            .confirmationDialog(
                "Delete Selected Downloads?",
                isPresented: $showBatchDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("Delete and Remove Files", role: .destructive) {
                    performBatchDelete(deleteFiles: true)
                }
                Button("Delete Jobs Only", role: .destructive) {
                    performBatchDelete(deleteFiles: false)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the selected downloads from their clients. This action can’t be undone.")
            }

    }

    @ViewBuilder
    private func managementDestination(_ route: DownloadsManagementRoute) -> some View {
        if route.requiresQBittorrent && !hasQBittorrentServer {
            // Reachable from More's search even with no torrent client configured, so
            // it points at Client Management - the place in *this* tab where you'd add
            // one - rather than at Settings.
            ServiceSetupView(title: "qBittorrent Not Set Up", message: "Add a qBittorrent server to use its transfer stats, categories, and RSS tools.", systemImage: ServiceIdentity.qbittorrent.systemImage, actionTitle: "Client Management", onSetup: { managementRoute = .clients })
            .scrollableUnavailableState()
        } else {
            switch route {
            case .clients:
                DownloadClientManagementView()
                    .environment(syncService)
                    .environment(torrentService)
                    .environment(sabnzbdServiceManager)
            case .blocklist:
                // Blocklisting happens from the queue actions in this very view,
                // so the resulting list lives here too rather than in More.
                ArrBlocklistView()
                    .environment(arrServiceManager)
            case .torrents:
                // Unreachable: `applyRequestedRoute` diverts this to the tab's own
                // Torrents list rather than pushing one. Kept so the switch stays
                // exhaustive if the route is ever requested from somewhere new.
                EmptyView()
            case .transferStats:
                TorrentStatsView()
                    .environment(syncService)
            case .categoriesAndTags:
                QBittorrentCategoriesAndTagsView()
                    .environment(syncService)
                    .environment(torrentService)
            case .rssFeeds:
                QBittorrentRSSView()
                    .environment(torrentService)
            }
        }
    }

    /// The rows for the chosen section, narrowed to the chosen client. Switching the
    /// title menu changes this and nothing else - no view is replaced.
    private var items: [DownloadListItem] {
        viewModel.items(
            for: selectedSection,
            scope: titleDestination.scope,
            serviceManager: arrServiceManager,
            torrents: syncService.torrents,
            sabActiveJobs: sabnzbdServiceManager.activeJobs,
            sabHistoryJobs: sabnzbdServiceManager.historyJobs,
            sabRevision: sabnzbdServiceManager.queueRevision,
            torrentsRevision: syncService.torrentsRevision,
            sortedBy: sortOrder
        )
    }

    /// Download ids currently sitting in more than one Arr instance's queue.
    ///
    /// Recomputed from the same `queueItemsBySource` the list below already
    /// renders - no extra polling, no cache of its own, and nothing left over
    /// once the collision resolves itself on the next poll. See
    /// `QueueDownloadCollisionDetector` for why this lives here rather than in
    /// `ConfigurationAudit`.
    private var queueDownloadCollisions: [QueueDownloadCollisionDetector.Collision] {
        guard ConfigurationAttention.isContextuallyVisible else {
            // Same UI-test gate the configuration banners use, and for the same
            // reason: a fixture server's queue rows are handcrafted per journey
            // and not written to avoid sharing a downloadId, so a collision
            // banner would appear over screens the journey suites never expected
            // to have one, and misattribute an unrelated failure to a UI element
            // that isn't part of what's being tested.
            return []
        }
        return QueueDownloadCollisionDetector.find(in: arrServiceManager.queueItemsBySource)
    }

    @ViewBuilder
    private var content: some View {
        if let scopedFailure, items.isEmpty {
            // A scope names one client, so when that client is unreachable this list
            // has to say so. Showing an empty list instead would report "no
            // downloads" for a server that is simply refusing to answer - and an
            // expired API key would look exactly like an idle queue.
            ServiceErrorView(
                title: scopedFailure.title,
                message: scopedFailure.message,
                identity: scopedFailure.identity,
                onRetry: { scopedFailure.retry() }
            )
            .screenFillingListState()
        } else if isInitialLoadPending && items.isEmpty {
            TrawlInitialLoadingView(label: "Loading downloads")
                .screenFillingListState()
        } else if let errorMessage = arrServiceManager.queueError,
                  items.isEmpty,
                  titleDestination == .downloads,
                  !hasQBittorrentServer,
                  !hasSABnzbdServer,
                  hasArrDownloadSource {
            ServiceErrorView(
                title: "Downloads Unavailable",
                message: errorMessage,
                onRetry: { await viewModel.refresh(serviceManager: arrServiceManager, retryDisconnected: true) }
            )
            .screenFillingListState()
        } else {
            // Keep the List mounted even when filtering yields zero results so the
            // segment-bar search field doesn't lose keyboard focus the moment the
            // results drop to empty. Swapping the List out for the empty state
            // tears down the scroll container and resigns first responder.
            VStack(spacing: 0) {
                sourceWarnings

                ZStack {
                    list
                        .opacity(items.isEmpty ? 0 : 1)
                        .allowsHitTesting(!items.isEmpty)

                    if items.isEmpty {
                        emptyState
                    }
                }
            }
        }
    }

    private var isInitialLoadPending: Bool {
        switch titleDestination {
        case .downloads:
            let arrPending = hasArrDownloadSource && !arrServiceManager.hasLoadedQueueOnce
            let torrentPending = hasQBittorrentServer && !syncService.hasRefreshedOnce && syncService.lastError == nil
            let sabPending = hasSABnzbdServer
                && !sabnzbdServiceManager.hasRefreshedOnce
                && sabnzbdServiceManager.connectionError == nil
            return arrPending || torrentPending || sabPending
        case .sabQueue:
            return hasSABnzbdServer
                && !sabnzbdServiceManager.hasRefreshedOnce
                && sabnzbdServiceManager.connectionError == nil
        case .torrents:
            return hasQBittorrentServer
                && !syncService.hasRefreshedOnce
                && syncService.lastError == nil
        }
    }

    /// A failing SABnzbd must not blank this screen - it is a unified view and
    /// qBittorrent may still be perfectly healthy - but it must not fail silently
    /// either. Before this, a rejected API key simply made SABnzbd's jobs vanish
    /// from the list with no explanation anywhere on the Downloads tab; the only
    /// place that surfaced `connectionError` was the SABnzbd manager screen, four
    /// navigations away.
    @ViewBuilder
    private var sourceWarnings: some View {
        if titleDestination != .torrents,
           hasSABnzbdServer,
           let message = sabnzbdServiceManager.connectionError {
            ServiceErrorView(
                title: "SABnzbd Unavailable",
                message: message,
                identity: .sabnzbd,
                hasContent: true,
                onRetry: { await sabnzbdServiceManager.refresh() }
            )
        }
        if titleDestination != .sabQueue,
           hasQBittorrentServer,
           let error = syncService.lastError {
            ServiceErrorView(
                title: "qBittorrent Unavailable",
                message: error.localizedDescription,
                identity: .qbittorrent,
                hasContent: true,
                onRetry: { await syncService.refreshNow() }
            )
        }
        if titleDestination == .downloads,
           hasArrDownloadSource,
           let message = arrServiceManager.queueError {
            ServiceErrorView(
                title: "Arr Queue Unavailable",
                message: message,
                hasContent: true,
                onRetry: { await viewModel.refresh(serviceManager: arrServiceManager, retryDisconnected: true) }
            )
        }
    }

    /// The failure to show when the list is scoped to one client and that client
    /// cannot answer. Nil on the blended list, which still has other clients' rows
    /// to show and its own empty state to fall back on.
    private struct ScopedFailure {
        let identity: ServiceIdentity
        let title: String
        let message: String
        let retry: () -> Void
    }

    private var scopedFailure: ScopedFailure? {
        switch titleDestination {
        case .downloads:
            return nil
        case .sabQueue:
            guard let message = sabnzbdServiceManager.connectionError else { return nil }
            return ScopedFailure(identity: .sabnzbd, title: "SABnzbd Unavailable", message: message) {
                Task { await sabnzbdServiceManager.refresh() }
            }
        case .torrents:
            guard let error = syncService.lastError else { return nil }
            return ScopedFailure(identity: .qbittorrent, title: "qBittorrent Unavailable", message: error.localizedDescription) {
                Task { await syncService.refreshNow() }
            }
        }
    }

    /// True while the list is driving a detail column rather than pushing.
    ///
    /// Editing wins when both are available: a split view still needs multi-select
    /// while the user is picking rows to delete, and the two selections cannot share
    /// one `List` - one is a set of row ids, the other an optional destination.
    private var isDrivingDetailColumn: Bool {
        detailSelection != nil && !editMode.isEditing
    }

    private var list: some View {
        // Rows drop their `NavigationLink` while editing (see `rowLink`), so
        // selecting never fights with pushing and there is no second tap handler to
        // keep in step.
        selectableList {
            if selectedSection == .issues {
                issueGroups
            } else {
                ForEach(items) { item in
                    listRow(for: item)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        #if os(iOS)
        .environment(\.editMode, swiftUIEditMode)
        #endif
        .animation(.default, value: items.map(\.id))
        .animation(.snappy, value: editMode.isEditing)
        .onChange(of: items.map(\.id)) { _, _ in reconcileDetailSelection() }
    }

    /// Issues grouped by cause, each headed by what happened and its one fix.
    @ViewBuilder
    private var issueGroups: some View {
        ForEach(ImportIssueGroup.groups(items)) { group in
            Section {
                ImportIssueGroupHeader(
                    group: group,
                    scheduled: viewModel.scheduledIssueFix?.cause == group.cause ? viewModel.scheduledIssueFix : nil,
                    isWorking: viewModel.workingIssueCauses.contains(group.cause),
                    onFix: { applyFix(to: group) },
                    onUndo: { viewModel.undoIssueFix() },
                    onOpenPathMappings: { showPathMappings = true }
                )
                .selectionDisabled(true)
                .listRowBackground(Color.clear)
                // A header, not a row: no hairline above it (the end of the last
                // group) or below it (as if it were the first download).
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))

                let isExpanded = expandedIssueCauses.contains(group.cause)
                let shown = isExpanded ? group.items : Array(group.items.prefix(Self.collapsedIssueRowCount))
                ForEach(shown) { item in
                    listRow(for: item)
                }
                if group.items.count > Self.collapsedIssueRowCount {
                    Button(isExpanded ? "Show Fewer" : "Show All \(group.items.count)") {
                        withAnimation(.snappy) {
                            if isExpanded {
                                expandedIssueCauses.remove(group.cause)
                            } else {
                                expandedIssueCauses.insert(group.cause)
                            }
                        }
                    }
                    .font(.subheadline)
                    .selectionDisabled(true)
                    .listRowBackground(Color.clear)
                }
            }
        }
    }

    private static let collapsedIssueRowCount = 3

    private func applyFix(to group: ImportIssueGroup) {
        let center = notificationCenter
        let cause = group.cause
        let servers = Set(group.fixableQueueItems.map(\.source))
            .sorted { $0.rawValue < $1.rawValue }
            .map(\.displayName)
            .formatted(.list(type: .or))
        viewModel.applyFix(to: group, serviceManager: arrServiceManager) { result in
            if cause.fix == .checkAgain {
                Self.reportCheckAgain(result, servers: servers, center: center)
                return
            }
            if let firstError = result.firstError {
                center.showError(title: "Couldn’t Fix All", message: firstError)
            } else if result.fixed > 0 {
                let noun = result.fixed == 1 ? "download" : "downloads"
                let message: String = switch cause.fix {
                case .remove: "Removed \(result.fixed) \(noun) you already have."
                case .blocklistAndSearch: "Blocklisted \(result.fixed) \(noun) and searched again."
                case .checkAgain, .none: ""
                }
                center.showSuccess(title: "Issues Fixed", message: message, isOutcome: true)
            }
        }
    }

    /// Says what the re-check found, not that one was asked for.
    private static func reportCheckAgain(_ result: ImportIssueFixResult, servers: String, center: InAppNotificationCenter) {
        if let error = result.firstError {
            center.showError(title: "Couldn’t Check Again", message: error)
            return
        }
        guard result.imported + result.otherProblem > 0 else {
            center.showError(
                title: "Still Can’t Import",
                message: "\(servers) checked again and still can’t find the files where the download client saved them. Fix the download folder path or a remote path mapping on the server first."
            )
            return
        }
        var parts: [String] = []
        if result.imported > 0 {
            parts.append("Imported \(result.imported) \(result.imported == 1 ? "download" : "downloads").")
        }
        if result.otherProblem > 0 {
            parts.append(result.otherProblem == 1
                ? "1 can be reached now but has a different problem."
                : "\(result.otherProblem) can be reached now but have a different problem.")
        }
        if result.stillStuck > 0 {
            parts.append("\(result.stillStuck) still can’t be reached.")
        }
        center.showSuccess(
            title: result.imported > 0 ? "Imported" : "Files Found",
            message: parts.joined(separator: " "),
            isOutcome: true
        )
    }

    private func retryPathGroupAfterMappingChange() {
        guard let group = ImportIssueGroup.groups(items).first(where: { $0.cause == .path }) else { return }
        applyFix(to: group)
    }

    /// Drops the detail column's selection once the download it names has left the
    /// list.
    ///
    /// Deliberately not the libraries' rule, which also *opens* the first row on
    /// arrival. A library is a stable list where landing on something beats landing
    /// on an empty pane; this list churns - downloads finish and disappear on their
    /// own - and auto-selecting would take the detail column away from whatever the
    /// user was reading every time it did. Clearing a selection that no longer exists
    /// is the half that is unambiguously right: the alternative is a detail view of a
    /// download that has gone.
    private func reconcileDetailSelection() {
        guard let detailSelection, let current = detailSelection.wrappedValue else { return }
        guard !items.contains(where: { detailDestination(for: $0) == current }) else { return }
        detailSelection.wrappedValue = nil
    }

    @ViewBuilder
    private func selectableList<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if let detailSelection, !editMode.isEditing {
            List(selection: detailSelection) { content() }
        } else {
            List(selection: selectedRowIDsBinding) { content() }
        }
    }

    /// One row, tagged for whichever selection the list is currently running.
    ///
    /// The tag is applied only while the detail column is being driven: a `.tag` of
    /// the wrong type is silently ignored by `List`, and leaving a destination tag on
    /// a row whose list selects by id is exactly the kind of mismatch that shows up
    /// later as "selection stopped working" rather than as a compile error.
    @ViewBuilder
    private func listRow(for item: DownloadListItem) -> some View {
        if isDrivingDetailColumn, let destination = detailDestination(for: item) {
            row(for: item)
                // The tag is the destination itself, not an optional wrapping one:
                // `List` matches a tag against its selection by type, and an
                // `Optional<DownloadDetailSelection>` tag never matches a
                // `DownloadDetailSelection` selection - the rows simply stop
                // selecting, with nothing to say why.
                .tag(destination)
                .listRowBackground(detailRowBackground(for: item))
        } else if isDrivingDetailColumn {
            row(for: item)
                .selectionDisabled(true)
                .listRowBackground(Color.clear)
        } else {
            row(for: item)
                // A row that names no client cannot be acted on - a history
                // entry, or an *arr queue row whose download Trawl can't reach.
                // Making those unselectable is stricter than the hand-rolled
                // version, which let them be ticked and then dropped them from
                // the batch without saying so.
                .selectionDisabled(item.batchTarget == nil)
                // The list draws over the services gradient with its own background
                // hidden, so a row that keeps the default `systemBackground` punches
                // an opaque block through it - black in dark mode.
                .listRowBackground(Color.clear)
        }
    }

    /// What this row opens in the detail column, if anything.
    ///
    /// An Arr queue row resolves to whichever client is actually carrying the grab,
    /// which is the same screen that client's own row opens. That is deliberate: the
    /// two rows are two views of one download, and selecting either should leave the
    /// detail column showing the same thing.
    /// Lives on `DownloadListItem` - see `DownloadListItem.detailDestination`. Which
    /// screen a row opens is the load-bearing half of the split-view route, and a
    /// version that only existed inside this view could not be tested, exactly as
    /// `batchTarget` could not before it moved.
    private func detailDestination(for item: DownloadListItem) -> DownloadDetailSelection? {
        item.detailDestination
    }

    /// Rows are transparent so the services gradient shows through, and that
    /// transparency also swallows the system's selection tint - the row driving the
    /// detail column looked exactly like every other row. So it is drawn here.
    @ViewBuilder
    private func detailRowBackground(for item: DownloadListItem) -> some View {
        if let destination = detailDestination(for: item),
           destination == detailSelection?.wrappedValue {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.accentColor.opacity(0.16))
                .padding(.vertical, 2)
        } else {
            Color.clear
        }
    }

    // MARK: - Batch actions across mixed rows

    /// Resolution lives on `DownloadListItem` so it can be tested without a view:
    /// which rows a batch can act on is the load-bearing part of the mixed
    /// selection, and getting it wrong means silently skipping downloads or acting
    /// on the wrong client.
    private var selectedTargets: [DownloadBatchTarget] {
        var seen: Set<String> = []
        return selectedItems.compactMap(\.batchTarget).filter {
            seen.insert($0.identity).inserted
        }
    }

    private func torrentHashes(in targets: [DownloadBatchTarget]) -> [String] {
        targets.compactMap {
            if case .torrent(let torrent) = $0 { return torrent.hash }
            return nil
        }
    }

    private func sabJobs(in targets: [DownloadBatchTarget]) -> [SABnzbdJob] {
        targets.compactMap {
            if case .sab(let job) = $0 { return job }
            return nil
        }
    }

    /// Runs a batch across both clients and reports once. A selection that mixes a
    /// torrent, a SABnzbd job and an *arr row pointing at either is one action to
    /// the user, so it reads as one result - including when part of it could not be
    /// acted on at all.
    private func performBatch(
        verb: String,
        targets: [DownloadBatchTarget],
        torrents: @escaping ([String]) async throws -> Void,
        sab: (([SABnzbdJob]) async throws -> Void)?
    ) {
        let hashes = torrentHashes(in: targets)
        let jobs = sab == nil ? [] : sabJobs(in: targets)
        let skipped = selectedItems.count - (hashes.count + jobs.count)
        guard !hashes.isEmpty || !jobs.isEmpty else { return }

        Task { @MainActor in
            var failures: [String] = []
            if !hashes.isEmpty {
                do { try await torrents(hashes) } catch { failures.append(error.localizedDescription) }
            }
            if let sab, !jobs.isEmpty {
                do { try await sab(jobs) } catch { failures.append(error.localizedDescription) }
            }
            await syncService.refreshNow()
            await sabnzbdServiceManager.refresh()

            if let first = failures.first {
                notificationCenter.showError(title: "\(verb) Failed", message: first)
            } else {
                let acted = hashes.count + jobs.count
                notificationCenter.showSuccess(
                    title: verb,
                    message: skipped > 0
                        ? "\(acted) of \(selectedItems.count) - \(skipped) could not be \(verb.lowercased())."
                        : (acted == 1 ? "1 download." : "\(acted) downloads.")
                )
            }
            editMode = .inactive
            selectedRowIDs.removeAll()
        }
    }

    private func performBatchDelete(deleteFiles: Bool) {
        let targets = selectedTargets.filter(\.canDelete)
        performBatch(
            verb: "Deleted",
            targets: targets,
            torrents: { try await torrentService.deleteTorrents(hashes: $0, deleteFiles: deleteFiles) },
            sab: { try await sabnzbdServiceManager.delete(jobs: $0, deleteFiles: deleteFiles) }
        )
    }

    /// The rows a batch could actually act on. `Select All` and the toolbar's
    /// enablement are counted over these rather than over every row, so a list of
    /// nothing but history doesn't offer a selection that can't do anything.
    private var selectableItems: [DownloadListItem] {
        items.filter { $0.batchTarget != nil }
    }

    /// Everything the shared toolbar reads.
    private var publishedChromeSignature: String {
        [
            String(editMode.isEditing),
            String(selectedRowIDs.count),
            String(items.count),
            String(selectableItems.count),
            String(selectedTargets.count),
            String(selectedTargets.count(where: \.canPause)),
            String(selectedTargets.count(where: \.canResume)),
            String(selectedTargets.count(where: \.canRecheck)),
            String(alternativeSpeedEnabled),
            String(isUpdatingAlternativeSpeed),
            String(sabnzbdServiceManager.queue?.paused ?? false)
        ].joined(separator: "|")
    }

    private func publishChrome() {
        chrome.canSelect = true
        chrome.isSelecting = editMode.isEditing
        chrome.selectedCount = selectedRowIDs.count
        chrome.totalCount = selectableItems.count
        // Recheck is a qBittorrent concept, so it appears only when the selection
        // actually contains torrents rather than sitting permanently greyed.
        chrome.canRecheck = selectedTargets.contains(where: \.canRecheck)
        chrome.canPause = selectedTargets.contains(where: \.canPause)
        chrome.canResume = selectedTargets.contains(where: \.canResume)
        chrome.canDelete = selectedTargets.contains(where: \.canDelete)
        chrome.beginSelecting = { withAnimation { editMode = .active } }
        chrome.endSelecting = {
            withAnimation {
                editMode = .inactive
                selectedRowIDs.removeAll()
            }
        }
        chrome.toggleSelectAll = {
            let all = Set(selectableItems.map(\.id))
            withAnimation { selectedRowIDs = selectedRowIDs == all ? [] : all }
        }
        chrome.pauseSelected = {
            performBatch(
                verb: "Paused",
                targets: selectedTargets.filter(\.canPause),
                torrents: { try await torrentService.pauseTorrents(hashes: $0) },
                sab: { try await sabnzbdServiceManager.pause(jobs: $0) }
            )
        }
        chrome.resumeSelected = {
            performBatch(
                verb: "Resumed",
                targets: selectedTargets.filter(\.canResume),
                torrents: { try await torrentService.resumeTorrents(hashes: $0) },
                sab: { try await sabnzbdServiceManager.resume(jobs: $0) }
            )
        }
        chrome.recheckSelected = {
            performBatch(
                verb: "Rechecked",
                targets: selectedTargets.filter(\.canRecheck),
                torrents: { try await torrentService.recheckTorrents(hashes: $0) },
                sab: nil
            )
        }
        chrome.deleteSelected = { showBatchDeleteConfirm = true }
        chrome.extraActions = globalClientActions
    }

    private var globalClientActions: [DownloadsListChrome.ExtraAction] {
        var actions: [DownloadsListChrome.ExtraAction] = []
        if hasSABnzbdServer && titleDestination != .torrents {
            let isPaused = sabnzbdServiceManager.queue?.paused ?? false
            actions.append(.init(
                id: "sab-pause-all",
                title: isPaused ? "Resume All SABnzbd Jobs" : "Pause All SABnzbd Jobs",
                systemImage: isPaused ? "play.fill" : "pause.fill",
                perform: toggleSABnzbdQueue
            ))
        }
        if hasQBittorrentServer && titleDestination != .sabQueue {
            actions.append(.init(
                id: "qb-alt-speed",
                title: "Alternative Speed Mode",
                systemImage: "gauge.with.dots.needle.33percent",
                isOn: alternativeSpeedEnabled,
                isEnabled: !isUpdatingAlternativeSpeed,
                perform: toggleAlternativeSpeedMode
            ))
        }
        return actions
    }

    private func toggleSABnzbdQueue() {
        let resume = sabnzbdServiceManager.queue?.paused ?? false
        Task { @MainActor in
            do {
                if resume {
                    try await sabnzbdServiceManager.resumeAll()
                } else {
                    try await sabnzbdServiceManager.pauseAll()
                }
                notificationCenter.showSuccess(
                    title: resume ? "SABnzbd Resumed" : "SABnzbd Paused",
                    message: resume ? "All queued jobs resumed." : "All queued jobs paused."
                )
            } catch {
                notificationCenter.showError(title: "SABnzbd Action Failed", message: error.localizedDescription)
            }
        }
    }

    private func toggleAlternativeSpeedMode() {
        guard !isUpdatingAlternativeSpeed else { return }
        isUpdatingAlternativeSpeed = true
        Task { @MainActor in
            defer { isUpdatingAlternativeSpeed = false }
            do {
                try await torrentService.toggleAlternativeSpeed()
                alternativeSpeedEnabled = try await torrentService.isAlternativeSpeedEnabled()
                notificationCenter.showSuccess(
                    title: "Speed Mode Changed",
                    message: "Alternative speed mode is now \(alternativeSpeedEnabled ? "enabled" : "disabled")."
                )
            } catch {
                notificationCenter.showError(title: "Couldn’t Toggle Speed Mode", message: error.localizedDescription)
            }
        }
    }

    private var selectedItems: [DownloadListItem] {
        items.filter { selectedRowIDs.contains($0.id) }
    }

    /// A row that pushes when tapped normally, and is plain content while editing or
    /// while a detail column is being driven.
    ///
    /// `List` disables `NavigationLink`s in edit mode so its own tap can select the
    /// row - but a disabled link dims everything inside its label, so every row went
    /// grey the moment Select was pressed while still being perfectly selectable.
    /// Removing the link rather than letting it be disabled keeps the row at full
    /// strength; selection is the List's either way.
    ///
    /// The same applies beside a detail column, for a different reason. A
    /// `NavigationLink(destination:)` in a split view's *content* column presents
    /// into the *detail* column, and that presentation outlives the sidebar selection
    /// that made it: opening a download and then switching to Series swapped the
    /// detail column's root underneath while the download detail stayed sitting on
    /// top of it. Driving the column from state instead is what the libraries already
    /// do - see `ArrMediaListView.itemRow`.
    @ViewBuilder
    private func rowLink<Destination: View, Label: View>(
        @ViewBuilder destination: () -> Destination,
        @ViewBuilder label: () -> Label
    ) -> some View {
        if editMode.isEditing || isDrivingDetailColumn {
            label()
        } else {
            NavigationLink(destination: destination(), label: label)
        }
    }

    @ViewBuilder
    private func row(for item: DownloadListItem) -> some View {
        switch item {
        case .torrent(let torrent):
            rowLink {
                TorrentDetailView(torrentHash: torrent.hash)
                    .environment(syncService)
                    .environment(torrentService)
            } label: {
                torrentRow(for: torrent)
            }
            .contextMenu {
                if let record = libraryRecord(forDownloadID: torrent.hash) {
                    openInLibraryButton(for: record.value, source: record.instance.serviceType, instance: record.instance)
                }
                torrentActions(for: torrent)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if isPaused(torrent) {
                        Button("Resume", systemImage: "play.fill") {
                            performTorrentAction(successTitle: "Resumed", successMessage: torrent.name) {
                                try await torrentService.resumeTorrents(hashes: [torrent.hash])
                            }
                        }
                    .tint(.green)
                    } else {
                        Button("Pause", systemImage: "pause.fill") {
                            performTorrentAction(successTitle: "Paused", successMessage: torrent.name) {
                                try await torrentService.pauseTorrents(hashes: [torrent.hash])
                            }
                    }
                    .tint(.orange)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    torrentPendingDeletion = torrent
                }
                Button("Recheck", systemImage: "arrow.clockwise") {
                    performTorrentAction(successTitle: "Rechecking", successMessage: torrent.name) {
                        try await torrentService.recheckTorrents(hashes: [torrent.hash])
                    }
                }
                .tint(.blue)
            }

        case .arrQueue(let queueItem, let source, let linkedTorrent, let linkedSABJob, let instance):
            arrQueueRow(
                item: queueItem,
                source: source,
                linkedTorrent: linkedTorrent,
                linkedSABJob: linkedSABJob,
                instance: instance
            )

        case .arrHistory(let historyItem):
            HistoryRow(item: historyItem)

        case .sab(let job):
            // Mirrors the `.torrent` case: the NavigationLink owns the row, and
            // the context menu / swipe actions hang off the link so they keep
            // working alongside the push.
            rowLink {
                SABnzbdJobDetailView(jobID: job.id, fallbackName: job.name)
                    .environment(sabnzbdServiceManager)
            } label: {
                sabRow(for: job)
            }
                .contextMenu { sabActions(for: job) }
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if job.source == .queue {
                        if job.normalizedStatus == .paused {
                            Button("Resume", systemImage: "play.fill") {
                                performSABAction(successTitle: "Resumed", successMessage: job.name) {
                                    try await sabnzbdServiceManager.resume(job: job)
                                }
                            }
                            .tint(.green)
                        } else {
                            Button("Pause", systemImage: "pause.fill") {
                                performSABAction(successTitle: "Paused", successMessage: job.name) {
                                    try await sabnzbdServiceManager.pause(job: job)
                                }
                            }
                            .tint(.orange)
                        }
                        // After Pause/Resume deliberately: this edge allows a full
                        // swipe, which fires whichever button is first, and that
                        // has always been the pause control.
                        backgroundMonitorAction(for: job)
                            .tint(.indigo)
                    } else if job.normalizedStatus == .failed {
                        Button("Retry", systemImage: "arrow.clockwise") {
                            performSABAction(successTitle: "Retrying", successMessage: job.name) {
                                try await sabnzbdServiceManager.retry(job: job)
                            }
                        }
                        .tint(.blue)
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("Remove", systemImage: "trash", role: .destructive) {
                        sabJobPendingDeletion = job
                    }
                }
        }
    }

    // MARK: - Arr queue row

    /// Arr queue rows used to render as bare, untappable text whenever no torrent
    /// was linked - which is exactly the stuck-import case the Issues segment
    /// exists for. Every variant now leads somewhere: the torrent detail when a
    /// torrent is behind it, otherwise a tap opens the same actions the context
    /// menu offers.
    @ViewBuilder
    private func arrQueueRow(
        item: ArrQueueItem,
        source: ArrServiceType,
        linkedTorrent: Torrent?,
        linkedSABJob: SABnzbdJob?,
        instance: ArrInstanceRef?
    ) -> some View {
        let target = ArrQueueActionTarget(
            item: item,
            source: source,
            linkedTorrent: linkedTorrent,
            linkedSABJob: linkedSABJob,
            instance: instance
        )
        let isInFlight = queueActionInFlightIDs.contains(target.id)

        Group {
            if item.isImportIssueQueueItem, let mediaDestination = item.arrMediaDestination(instanceID: instance?.id) {
                // Import-issue rows navigate to the series/movie detail view so the
                // user lands directly on the resolution UI (Edit, Resolve, Remove,
                // Blocklist) rather than the dead-end TorrentDetailView.
                rowLink {
                    ArrMediaDetailPane(destination: mediaDestination)
                        .environment(syncService)
                } label: {
                    ArrInfoRowView(queueItem: item, source: source, linkedTorrent: linkedTorrent, instance: badgeInstance(instance, source))
                }
            } else if let linkedTorrent {
                rowLink {
                    TorrentDetailView(torrentHash: linkedTorrent.hash)
                        .environment(syncService)
                        .environment(torrentService)
                } label: {
                    ArrInfoRowView(queueItem: item, source: source, linkedTorrent: linkedTorrent, instance: badgeInstance(instance, source))
                }
            } else if let linkedSABJob {
                // A matched Usenet job is every bit as navigable as a matched
                // torrent - the detail view already exists and the `.sab` rows
                // use it. This branch was simply missing, so Arr rows backed by
                // SABnzbd dead-ended in the actions dialog.
                rowLink {
                    SABnzbdJobDetailView(jobID: linkedSABJob.id, fallbackName: linkedSABJob.name)
                        .environment(sabnzbdServiceManager)
                } label: {
                    ArrInfoRowView(
                        queueItem: item,
                        source: source,
                        linkedSABJob: linkedSABJob,
                        instance: badgeInstance(instance, source)
                    )
                }
            } else {
                let unlinkedContent = VStack(alignment: .leading, spacing: 4) {
                    ArrInfoRowView(queueItem: item, source: source, instance: badgeInstance(instance, source))
                    if showsUnlinkedNotice(for: item) {
                        unlinkedNotice
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if editMode.isEditing {
                    unlinkedContent
                } else {
                    Button {
                        queueActionTarget = target
                    } label: {
                        unlinkedContent.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .confirmationDialog(
            queueActionTarget?.item.title ?? "Queue Item",
            isPresented: queueActionDialogPresented(for: target.id),
            titleVisibility: .visible,
            presenting: queueActionTarget
        ) { target in
            arrQueueClientActions(
                linkedTorrent: target.linkedTorrent,
                linkedSABJob: target.linkedSABJob,
                includesSeparators: false
            )
            arrQueueRemovalActions(item: target.item, source: target.source, instance: target.instance)
            Button("Cancel", role: .cancel) { queueActionTarget = nil }
        }
        .disabled(isInFlight)
        .contextMenu {
            openInLibraryButton(for: item, source: source, instance: instance)
            if linkedTorrent != nil || linkedSABJob != nil {
                arrQueueClientActions(linkedTorrent: linkedTorrent, linkedSABJob: linkedSABJob)
                Divider()
            }
            arrQueueRemovalActions(item: item, source: source, instance: instance, confirmFirst: true)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Remove", systemImage: "xmark.circle", role: .destructive) {
                askToRemove(item: item, source: source, instance: instance, blocklist: false, searchAgain: false)
            }
            Button("Blocklist", systemImage: "hand.raised") {
                askToRemove(item: item, source: source, instance: instance, blocklist: true, searchAgain: false)
            }
            .tint(.orange)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if DownloadsViewModel.canSearchAgain(item, source: source) {
                Button("Search Again", systemImage: "magnifyingglass") {
                    askToRemove(item: item, source: source, instance: instance, blocklist: true, searchAgain: true)
                }
                .tint(.blue)
            }
        }
    }

    /// An Arr says this is downloading right now, but neither client Trawl is
    /// connected to has it. Usually that means the Arr is pointed at a download
    /// client Trawl can't see - the same disconnect `DownloadClientLinkChecker`
    /// reports over in Client Management.
    ///
    /// Deliberately narrow. Only "downloading" qualifies: an importing or moving
    /// item may have legitimately already left the client, and an item with no
    /// client configured at all isn't a mismatch, it's an empty setup.
    private func showsUnlinkedNotice(for item: ArrQueueItem) -> Bool {
        guard hasQBittorrentServer || hasSABnzbdServer else { return false }
        guard !item.isImportIssueQueueItem else { return false }
        return item.normalizedState == "downloading"
    }

    private var unlinkedNotice: some View {
        Label(
            "No matching download in the clients Trawl is connected to.",
            systemImage: "questionmark.circle"
        )
        .font(.caption)
        .foregroundStyle(.orange)
    }

    private func sabRow(for job: SABnzbdJob) -> some View {
        // A finished job Sonarr or Radarr can't import is not done: say so here
        // rather than only in Issues, in the cause's plain words.
        if let problem = arrServiceManager.importStatus(forDownloadID: job.id)?.problem {
            return ArrInfoRowView(
                icon: ("exclamationmark.triangle.fill", .orange),
                title: job.name,
                subtitleLeading: "Downloaded · Not imported",
                subtitleLeadingColor: .orange,
                subtitleTrailing: nil,
                chips: sabChips(for: job),
                message: (problem.title, Color.orange)
            )
        }
        return ArrInfoRowView(
            icon: (job.normalizedStatus.systemImage, job.normalizedStatus.color),
            title: job.name,
            subtitleLeading: job.normalizedStatus.displayName,
            subtitleLeadingColor: job.normalizedStatus.color,
            subtitleTrailing: job.timeRemaining,
            chips: sabChips(for: job),
            message: job.failureMessage.map { ($0, Color.red) }
        )
    }

    /// The torrent counterpart of `sabRow`'s import note.
    @ViewBuilder
    private func torrentRow(for torrent: Torrent) -> some View {
        if let problem = arrServiceManager.importStatus(forDownloadID: torrent.hash)?.problem {
            VStack(alignment: .leading, spacing: 2) {
                TorrentRowView(torrent: torrent)
                Label("Not imported · \(problem.title)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.bottom, 4)
            }
        } else {
            TorrentRowView(torrent: torrent)
        }
    }

    private func sabChips(for job: SABnzbdJob) -> [ArrReleaseInfoChip] {
        var chips = [
            ArrReleaseInfoChip("\(Int(job.progress * 100))%", color: job.normalizedStatus.color, isProminent: true),
            ArrReleaseInfoChip(job.downloadedSizeSummary, color: .secondary),
            ArrReleaseInfoChip("SABnzbd", color: .indigo)
        ]
        if let category = job.category, !category.isEmpty {
            chips.insert(ArrReleaseInfoChip(category, color: .primary), at: 1)
        }
        return chips
    }

    // MARK: - Row actions

    // `includesSeparators` is off inside confirmation dialogs, which drop any
    // non-button content anyway.
    /// "Open South Park" - the series or film a download is for, in the row's
    /// long-press menu rather than on the row, which already opens the download.
    @ViewBuilder
    private func openInLibraryButton(for item: ArrQueueItem, source: ArrServiceType, instance: ArrInstanceRef?) -> some View {
        if let destination = Self.libraryDestination(for: item, instanceID: instance?.id ?? arrServiceManager.refs(for: source).first?.id) {
            let title = libraryTitle(for: item, source: source, instanceID: instance?.id)
            Button {
                if isDrivingDetailColumn {
                    detailSelection?.wrappedValue = .arrMedia(destination)
                } else {
                    openedMedia = destination
                }
            } label: {
                Label(
                    "Open \(title ?? (item.movieId != nil ? "Movie" : "Series"))",
                    systemImage: item.movieId != nil ? "film" : "tv"
                )
            }
            Divider()
        }
    }

    /// Where a queue row's title lives, without the import-issue scroll the row's
    /// own tap asks for: this is "show me the show", not "fix the import".
    static func libraryDestination(for item: ArrQueueItem, instanceID: UUID?) -> ArrMediaDestination? {
        if let movieId = item.movieId {
            return .movie(id: movieId, instanceID: instanceID)
        }
        if let seriesId = item.seriesId {
            return .series(id: seriesId, instanceID: instanceID)
        }
        return nil
    }

    /// The library title a queue row is for, from the cached library. `nil` before
    /// the library has loaded, where the button falls back to "Open Series".
    private func libraryTitle(for item: ArrQueueItem, source: ArrServiceType, instanceID: UUID?) -> String? {
        let ids = instanceID.map { [$0] } ?? arrServiceManager.refs(for: source).map(\.id)
        if let movieId = item.movieId {
            return ids.lazy.compactMap { id in
                self.arrServiceManager.movieLibrary.items(for: id).first { $0.id == movieId }?.title
            }.first
        }
        if let seriesId = item.seriesId {
            return ids.lazy.compactMap { id in
                self.arrServiceManager.seriesLibrary.items(for: id).first { $0.id == seriesId }?.title
            }.first
        }
        return nil
    }

    /// The Sonarr or Radarr queue row that owns a client download, matched on the
    /// download ID the Arr recorded when it grabbed it.
    private func libraryRecord(forDownloadID downloadID: String) -> ArrInstanced<ArrQueueItem>? {
        arrServiceManager.queueItemsBySource.first {
            $0.value.downloadId?.caseInsensitiveCompare(downloadID) == .orderedSame
                && ($0.value.seriesId != nil || $0.value.movieId != nil)
        }
    }

    @ViewBuilder
    private func torrentActions(for torrent: Torrent, includesSeparators: Bool = true) -> some View {
        if isPaused(torrent) {
            Button("Resume", systemImage: "play.fill") {
                performTorrentAction(successTitle: "Resumed", successMessage: torrent.name) {
                    try await torrentService.resumeTorrents(hashes: [torrent.hash])
                }
            }
        } else {
            Button("Pause", systemImage: "pause.fill") {
                performTorrentAction(successTitle: "Paused", successMessage: torrent.name) {
                    try await torrentService.pauseTorrents(hashes: [torrent.hash])
                }
            }
        }
        Button("Recheck", systemImage: "arrow.clockwise") {
            performTorrentAction(successTitle: "Rechecking", successMessage: torrent.name) {
                try await torrentService.recheckTorrents(hashes: [torrent.hash])
            }
        }
        if includesSeparators { Divider() }
        Button("Delete", systemImage: "trash", role: .destructive) {
            torrentPendingDeletion = torrent
        }
    }

    @ViewBuilder
    private func sabActions(for job: SABnzbdJob, includesSeparators: Bool = true) -> some View {
        if job.source == .queue {
            backgroundMonitorAction(for: job)
            if job.normalizedStatus == .paused {
                Button("Resume", systemImage: "play.fill") {
                    performSABAction(successTitle: "Resumed", successMessage: job.name) {
                        try await sabnzbdServiceManager.resume(job: job)
                    }
                }
            } else {
                Button("Pause", systemImage: "pause.fill") {
                    performSABAction(successTitle: "Paused", successMessage: job.name) {
                        try await sabnzbdServiceManager.pause(job: job)
                    }
                }
            }
        }
        if job.normalizedStatus == .failed {
            Button("Retry", systemImage: "arrow.clockwise") {
                performSABAction(successTitle: "Retrying", successMessage: job.name) {
                    try await sabnzbdServiceManager.retry(job: job)
                }
            }
        }
        if includesSeparators { Divider() }
        Button("Remove", systemImage: "trash", role: .destructive) {
            sabJobPendingDeletion = job
        }
    }

    /// Keeps a SABnzbd download's progress on screen after the person leaves
    /// Trawl. Offered one session at a time, and only for SABnzbd: the system
    /// reads a progress bar that stalls or reverses as a stuck task worth
    /// prompting the person to cancel, which is every torrent's normal life.
    ///
    /// Named for the thing the person gets - a Live Activity - rather than for
    /// the polling behind it. The activity's own title keeps a verb
    /// ("Monitoring <job>"), because the Cancel button the system puts beside it
    /// ends the activity and cannot reach the server; a bare job name there
    /// would read as "cancel this download".
    @ViewBuilder
    private func backgroundMonitorAction(for job: SABnzbdJob) -> some View {
        if backgroundMonitor.isAvailable {
            if backgroundMonitor.monitoredJobIDs.contains(job.id) {
                Button("Stop Live Activity", systemImage: "timer") {
                    backgroundMonitor.stopMonitoring()
                }
            } else if !backgroundMonitor.isMonitoring, !job.normalizedStatus.isTerminal {
                Button("Start Live Activity", systemImage: "timer") {
                    startBackgroundMonitoring(of: job)
                }
            }
        }
    }

    private func startBackgroundMonitoring(of job: SABnzbdJob) {
        do {
            try backgroundMonitor.startMonitoring(
                jobs: [job],
                client: sabnzbdServiceManager.activeClient
            )
            notificationCenter.showSuccess(title: "Live Activity Started", message: job.name)
        } catch {
            notificationCenter.showError(
                title: "Couldn't Start Live Activity",
                message: error.localizedDescription
            )
        }
    }

    /// Client-side verbs for whatever is actually carrying an Arr queue item.
    @ViewBuilder
    private func arrQueueClientActions(
        linkedTorrent: Torrent?,
        linkedSABJob: SABnzbdJob?,
        includesSeparators: Bool = true
    ) -> some View {
        if let linkedTorrent {
            torrentActions(for: linkedTorrent, includesSeparators: includesSeparators)
        } else if let linkedSABJob {
            sabActions(for: linkedSABJob, includesSeparators: includesSeparators)
        }
    }

    @ViewBuilder
    /// The removal choices, shared by the tap dialog and the context menu.
    ///
    /// `confirmFirst` is for the context menu: a long-press menu is one stray tap
    /// from acting, while the tap dialog already names the item and is the question.
    private func arrQueueRemovalActions(
        item: ArrQueueItem,
        source: ArrServiceType,
        instance: ArrInstanceRef?,
        confirmFirst: Bool = false
    ) -> some View {
        let act = { (blocklist: Bool, searchAgain: Bool) in
            if confirmFirst {
                askToRemove(item: item, source: source, instance: instance, blocklist: blocklist, searchAgain: searchAgain)
            } else {
                performQueueAction(item: item, source: source, instance: instance, blocklist: blocklist, searchAgain: searchAgain)
            }
        }
        return Group {
            Button("Remove from Queue", systemImage: "xmark.circle", role: .destructive) {
                act(false, false)
            }
            Button("Blocklist & Remove", systemImage: "hand.raised", role: .destructive) {
                act(true, false)
            }
            if DownloadsViewModel.canSearchAgain(item, source: source) {
                Button("Blocklist & Search Again", systemImage: "magnifyingglass") {
                    act(true, true)
                }
            }
        }
    }

    private func askToRemove(
        item: ArrQueueItem,
        source: ArrServiceType,
        instance: ArrInstanceRef?,
        blocklist: Bool,
        searchAgain: Bool
    ) {
        queueRemovalAwaitingConfirmation = PendingQueueRemoval(
            item: item,
            source: source,
            instance: instance,
            blocklist: blocklist,
            searchAgain: searchAgain
        )
    }

    /// Whether to badge a row with its server. Suppressed when only one instance
    /// of that service is configured - the badge would then label every Sonarr row
    /// "Sonarr" and say nothing. Routing still uses the real instance either way.
    private func badgeInstance(_ instance: ArrInstanceRef?, _ source: ArrServiceType) -> ArrInstanceRef? {
        guard arrServiceManager.showsInstanceProvenance(for: source) else { return nil }
        return instance
    }

    private func isPaused(_ torrent: Torrent) -> Bool {
        switch torrent.state {
        case .pausedDL, .pausedUP, .stoppedDL, .stoppedUP: true
        default: false
        }
    }

    // MARK: - Performing actions

    private func performQueueAction(
        item: ArrQueueItem,
        source: ArrServiceType,
        instance: ArrInstanceRef?,
        blocklist: Bool,
        searchAgain: Bool
    ) {
        queueActionTarget = nil
        let key = ArrQueueActionTarget.id(for: item, source: source, instance: instance)
        guard !queueActionInFlightIDs.contains(key) else { return }
        queueActionInFlightIDs.insert(key)

        Task { @MainActor in
            defer { queueActionInFlightIDs.remove(key) }
            let failure = await viewModel.removeQueueItem(
                item,
                source: source,
                instance: instance,
                blocklist: blocklist,
                searchAgain: searchAgain,
                serviceManager: arrServiceManager
            )
            if let failure {
                notificationCenter.showError(title: "Queue Action Failed", message: failure)
            } else if searchAgain {
                notificationCenter.showSuccess(
                    title: "Searching Again",
                    message: "The release was blocklisted and a new search was started."
                )
            } else if blocklist {
                notificationCenter.showSuccess(
                    title: "Blocked",
                    message: "The queue item was removed and blocklisted."
                )
            } else {
                notificationCenter.showSuccess(
                    title: "Removed",
                    message: "The queue item was removed from \(source.displayName)."
                )
            }
        }
    }

    private func deletePendingTorrent(deleteFiles: Bool) {
        guard let torrent = torrentPendingDeletion else { return }
        torrentPendingDeletion = nil
        performTorrentAction(successTitle: "Deleted", successMessage: torrent.name) {
            try await torrentService.deleteTorrents(hashes: [torrent.hash], deleteFiles: deleteFiles)
        }
    }

    private func deletePendingSABJob(deleteFiles: Bool) {
        guard let job = sabJobPendingDeletion else { return }
        sabJobPendingDeletion = nil
        performSABAction(successTitle: "Removed", successMessage: job.name) {
            if job.source == .queue {
                try await sabnzbdServiceManager.delete(job: job, deleteFiles: deleteFiles)
            } else {
                try await sabnzbdServiceManager.deleteHistory(job: job, permanently: true, deleteFiles: deleteFiles)
            }
        }
    }

    /// qBittorrent commands don't push, so pull a fresh sync rather than waiting
    /// out the poll interval.
    private func performTorrentAction(
        successTitle: String,
        successMessage: String,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        Task { @MainActor in
            do {
                try await operation()
                await syncService.refreshNow()
                notificationCenter.showSuccess(title: successTitle, message: successMessage)
            } catch {
                notificationCenter.showError(
                    title: "Torrent Action Failed",
                    message: error.localizedDescription
                )
            }
        }
    }

    /// `SABnzbdServiceManager` refreshes itself after each job action.
    private func performSABAction(
        successTitle: String,
        successMessage: String,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        Task { @MainActor in
            do {
                try await operation()
                notificationCenter.showSuccess(title: successTitle, message: successMessage)
            } catch {
                notificationCenter.showError(
                    title: "SABnzbd Action Failed",
                    message: error.localizedDescription
                )
            }
        }
    }

    private var torrentDeletionPresented: Binding<Bool> {
        Binding(
            get: { torrentPendingDeletion != nil },
            set: { if !$0 { torrentPendingDeletion = nil } }
        )
    }

    private var sabDeletionPresented: Binding<Bool> {
        Binding(
            get: { sabJobPendingDeletion != nil },
            set: { if !$0 { sabJobPendingDeletion = nil } }
        )
    }

    /// Held at the list, beside the torrent and SABnzbd delete dialogs that already
    /// work from a swipe. Attached to the row instead, it never appeared after the
    /// swipe (`DownloadsJourneyUITests.testSwipeRemovalAsksBeforeDeletingTheDownload`).
    private var queueRemovalConfirmationPresented: Binding<Bool> {
        Binding(
            get: { queueRemovalAwaitingConfirmation != nil },
            set: { if !$0 { queueRemovalAwaitingConfirmation = nil } }
        )
    }

    private func queueActionDialogPresented(for id: String) -> Binding<Bool> {
        Binding(
            get: { queueActionTarget?.id == id },
            set: { if !$0, queueActionTarget?.id == id { queueActionTarget = nil } }
        )
    }

    @ViewBuilder
    private var emptyState: some View {
        let query = viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            ContentUnavailableView {
                Label(emptyTitle, systemImage: emptySystemImage)
            } description: {
                Text(emptyDescription)
            }
            .scrollableUnavailableState()
        } else {
            ContentUnavailableView.search(text: query)
                .scrollableUnavailableState()
        }
    }

    private var emptyTitle: String {
        switch selectedSection {
        case .active: "No Active Downloads"
        case .queue: "Queue is Empty"
        case .completed: "Nothing Completed"
        case .seeding: "Nothing Seeding"
        case .history: "No Download History"
        case .issues: "No Download Issues"
        }
    }

    private var emptyDescription: String {
        switch (titleDestination, selectedSection) {
        case (.sabQueue, .active): "Downloads, repairs, unpacking, and post-processing will appear here."
        case (.sabQueue, .queue): "Paused and waiting SABnzbd jobs will appear here."
        case (.sabQueue, .history): "Completed and failed SABnzbd jobs will appear here."
        case (.sabQueue, .issues): "Failed SABnzbd jobs will appear here."
        case (.torrents, .active): "Downloading torrents will appear here."
        case (.torrents, .queue): "Paused and queued torrents will appear here."
        case (.torrents, .completed): "Finished torrents that are stopped or paused will appear here."
        case (.torrents, .seeding): "Finished torrents that are still uploading will appear here."
        case (.torrents, .issues): "Torrents with client errors will appear here."
        case (.downloads, .active): "Downloads, repairs, unpacking, and imports in progress will appear here."
        case (.downloads, .queue): "Downloads waiting for a client or import will appear here."
        case (.downloads, .completed): "Finished downloads will appear here."
        case (.downloads, .seeding): "Finished torrents that are still uploading will appear here."
        case (.downloads, .history): "Completed and failed grabs and imports will appear here."
        case (.downloads, .issues): "Client failures and imports requiring attention will appear here."
        case (.sabQueue, .completed): "Finished SABnzbd jobs appear in History."
        case (.sabQueue, .seeding): "SABnzbd jobs do not have a seeding state."
        case (_, .history): "Download history will appear here."
        }
    }

    private var emptySystemImage: String {
        switch selectedSection {
        case .active: "arrow.down.circle"
        case .queue: "tray"
        case .completed: "checkmark.circle"
        case .seeding: "arrow.up.circle"
        case .history: "clock.arrow.circlepath"
        case .issues: "exclamationmark.triangle"
        }
    }

    /// While selecting, the title counts the selection and the subtitle keeps the
    /// list's own size, so "how many have I picked, out of how many" reads in one
    /// glance without a second line of chrome.
    private var navigationTitleText: String {
        guard editMode.isEditing else { return showsTitleMenu ? "" : "Downloads" }
        let selected = selectedRowIDs.count
        return selected == 1 ? "1 Selected" : "\(selected) Selected"
    }

    private var navigationSubtitle: String {
        let count = items.count
        return count == 1 ? "1 item" : "\(count) items"
    }

    /// Seeding is torrent-only. Completed belongs to the blended and torrent scopes;
    /// SABnzbd's successful terminal jobs already appear in its History alongside
    /// failures, so showing Completed there would be a redundant partial history.
    /// Sections are also dropped when their relevant client is absent or empty.
    ///
    /// The segment the user is currently *on* always stays, even once it empties.
    /// Pausing the last seeding torrent while sitting on Seeding would otherwise
    /// yank the tab out from under them mid-action; instead the segment holds with
    /// its empty state and only disappears - animated, with the selection change -
    /// once they move somewhere else.
    ///
    /// The counts are taken straight from the client caches rather than through the
    /// view model: this runs on every body pass, and the full match/sort pipeline is
    /// far too expensive to drive a segment bar with.
    private var visibleSections: [DownloadSection] {
        // Segments with nothing in them are hidden too - an empty Queue or History
        // is a tap that only says "nothing here". The one the user is on stays.
        let available = availableSections
        return DownloadsViewModel.visibleSections(
            available, nonEmpty: nonEmptySections(available), selected: selectedSection
        )
    }

    private func nonEmptySections(_ candidates: [DownloadSection]) -> Set<DownloadSection> {
        viewModel.nonEmptySections(
            candidates,
            scope: titleDestination.scope,
            serviceManager: arrServiceManager,
            torrents: syncService.torrents,
            sabActiveJobs: sabnzbdServiceManager.activeJobs,
            sabHistoryJobs: sabnzbdServiceManager.historyJobs,
            sabRevision: sabnzbdServiceManager.queueRevision,
            torrentsRevision: syncService.torrentsRevision
        )
    }

    /// Opening on an empty segment while another has something in it lands on the
    /// first one that does. Only on arrival: once the user is on a segment it stays.
    private func landOnANonEmptySection() {
        let available = availableSections
        if let landing = DownloadsViewModel.landingSection(
            available, nonEmpty: nonEmptySections(available), selected: selectedSection
        ) {
            selectedSection = landing
        }
    }

    /// The segments this client and configuration can offer, before hiding empties.
    private var availableSections: [DownloadSection] {
        DownloadSection.allCases.filter { section in
            guard titleDestination.supports(section) else { return false }

            return switch section {
            case .completed:
                switch titleDestination {
                case .downloads:
                    (hasQBittorrentServer || hasSABnzbdServer)
                        && (hasCompletedDownloads || selectedSection == .completed)
                case .torrents:
                    hasQBittorrentServer && (hasCompletedTorrents || selectedSection == .completed)
                case .sabQueue:
                    false
                }
            case .seeding:
                hasQBittorrentServer && (hasSeedingTorrents || selectedSection == .seeding)
            case .history:
                switch titleDestination {
                case .downloads: hasSABnzbdServer || hasArrDownloadSource
                case .sabQueue: true
                case .torrents: false
                }
            case .active, .queue, .issues:
                true
            }
        }
    }

    private var hasSeedingTorrents: Bool {
        syncService.torrents.values.contains { $0.state.filterCategory == .seeding }
    }

    private var hasCompletedTorrents: Bool {
        syncService.torrents.values.contains { $0.state.isCompleted && $0.state.filterCategory == .paused }
    }

    private var hasCompletedDownloads: Bool {
        hasCompletedTorrents
            || sabnzbdServiceManager.historyJobs.contains { $0.normalizedStatus == .completed }
    }

    private var hasQBittorrentServer: Bool {
        !qbittorrentServers.isEmpty
    }

    private var hasSABnzbdServer: Bool {
        !sabnzbdProfiles.isEmpty
    }

    private var hasArrDownloadSource: Bool {
        arrServiceManager.hasSonarrInstance || arrServiceManager.hasRadarrInstance
    }

    /// Keyed on every configured server, not the active pair: the queue this screen
    /// shows is the union of both, so a second server connecting has to reload it.
    private var reloadKey: String {
        arrServiceManager.arrConnectionKey
    }

    /// The blend of whichever download clients are configured, reusing the same
    /// mesh the More tab builds from its own services. A qBittorrent-and-SABnzbd
    /// setup reads as both; one client reads as that one; neither falls back to the
    /// plain grouped background rather than inventing a colour.
    ///
    /// Only the blended list uses this. Switching to SABnzbd or Torrents shows those
    /// views' own single-service gradients, which is the point - the background says
    /// which list you are on.
    private var backgroundGradient: some View {
        MoreServicesGradientBackground(services: configuredDownloadServices)
            .animation(.snappy, value: titleDestination)
    }

    /// The colours behind the list follow what the list is showing.
    ///
    /// The blended list mixes both clients, so the background does too. Narrow to one
    /// client and the background narrows with it - that is the same single-service
    /// gradient those lists used to carry when they were separate screens, which is
    /// what makes the switch read as changing *what you are looking at* rather than
    /// just filtering it. An unconfigured client contributes nothing, so a
    /// SABnzbd-only setup never shows a qBittorrent tint.
    private var configuredDownloadServices: [ServiceIdentity] {
        switch titleDestination {
        case .downloads:
            var identities: [ServiceIdentity] = []
            if hasQBittorrentServer { identities.append(.qbittorrent) }
            if hasSABnzbdServer { identities.append(.sabnzbd) }
            return identities
        case .torrents:
            return hasQBittorrentServer ? [.qbittorrent] : []
        case .sabQueue:
            return hasSABnzbdServer ? [.sabnzbd] : []
        }
    }
}

/// The Arr queue row a confirmation dialog is acting on, plus whatever download
/// client is carrying it so the dialog can offer that client's verbs inline.
private struct ArrQueueActionTarget: Identifiable {
    let item: ArrQueueItem
    let source: ArrServiceType
    let linkedTorrent: Torrent?
    let linkedSABJob: SABnzbdJob?
    let instance: ArrInstanceRef?

    var id: String { Self.id(for: item, source: source, instance: instance) }

    /// Keyed by instance as well as service: an in-flight removal on the HD
    /// server must not disable the identically-numbered row on the 4K one.
    static func id(for item: ArrQueueItem, source: ArrServiceType, instance: ArrInstanceRef?) -> String {
        "\(instance?.id.uuidString ?? source.rawValue)-\(item.id)"
    }
}

/// A queue removal asked for from a swipe or the context menu, held while its
/// confirmation is up.
private struct PendingQueueRemoval: Identifiable {
    let item: ArrQueueItem
    let source: ArrServiceType
    let instance: ArrInstanceRef?
    let blocklist: Bool
    let searchAgain: Bool

    var id: String { ArrQueueActionTarget.id(for: item, source: source, instance: instance) }

    var confirmation: DownloadsViewModel.QueueRemovalConfirmation {
        DownloadsViewModel.removalConfirmation(for: item, source: source, blocklist: blocklist, searchAgain: searchAgain)
    }
}

private extension DownloadSection {
    var segmentBarItem: TrawlSegmentBarItem<Self> {
        TrawlSegmentBarItem(rawValue, value: self)
    }
}

/// The three peer lists the Downloads tab can show.
///
/// SABnzbd's queue and qBittorrent's torrents used to live two pushes deep behind
/// Client Management, which put a client's own downloads under a heading about
/// configuring clients. They are the same kind of thing as the unified list, so
/// they sit beside it.
enum DownloadsTitleDestination: String, CaseIterable, Identifiable, Hashable {
    case downloads
    case sabQueue
    case torrents

    var id: String { rawValue }

    /// Which downloads this destination lists. The destination is a filter, not a
    /// screen - that distinction is the whole point of the tab being one view.
    var scope: DownloadsViewModel.DownloadScope {
        switch self {
        case .downloads: .all
        case .sabQueue: .sab
        case .torrents: .torrents
        }
    }

    var title: String {
        switch self {
        case .downloads: "Downloads"
        case .sabQueue: "SABnzbd"
        case .torrents: "Torrents"
        }
    }

    var systemImage: String {
        switch self {
        case .downloads: "tray.and.arrow.down"
        case .sabQueue: ServiceIdentity.sabnzbd.systemImage
        case .torrents: "arrow.down.circle.fill"
        }
    }

    /// SABnzbd has no seeding state. Its History is the terminal ledger, with
    /// Completed as the successful subset, so a second Completed segment adds no
    /// information when the title destination is scoped to SABnzbd alone.
    func supports(_ section: DownloadSection) -> Bool {
        switch (self, section) {
        case (.sabQueue, .completed), (.sabQueue, .seeding):
            false
        case (.torrents, .history):
            false
        default:
            true
        }
    }
}

extension EnvironmentValues {
    /// Closes the sheet hosting Downloads; nil wherever Downloads is not in one.
    @Entry var downloadsSheetClose: (() -> Void)? = nil
}
