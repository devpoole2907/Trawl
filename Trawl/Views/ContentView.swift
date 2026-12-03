import SwiftUI
import SwiftData
#if os(iOS)
import UIKit
#endif
#if os(macOS)
import AppKit
#endif

extension Notification.Name {
    /// Posted by the Mac menu bar's Settings command. A notification rather than a
    /// binding because the command lives on the `Scene` and the selection lives in
    /// `ContentView`, and threading one into the other would mean hoisting the app's
    /// whole navigation state up a level for one menu item.
    static let trawlOpenSettings = Notification.Name("com.poole.james.Trawl.openSettings")
    /// Posted by the menu bar Tools commands to execute global quick actions.
    static let trawlQuickAction = Notification.Name("com.poole.james.Trawl.quickAction")
}

#if os(iOS)
private let notificationSheetTransitionID = "recent-notifications-accessory"
#endif

/// A sidebar search result, tapped.
///
/// Exists only to hold `dismissSearch`. Clearing `sidebarSearch` empties the field
/// but does not *leave* search: iOS keeps the search presentation up, covering the
/// sidebar's own rows with an empty results container, so the screen the result
/// opened arrives with no way back to anything else. Only `dismissSearch` puts the
/// rows back, and it has to be read from a view inside the `.searchable` content -
/// `ContentView`'s own body applies the modifier, so it is outside it and reads a
/// no-op version of the action.
///
/// Found on an iPad run: after choosing "Quality Profiles" from the sidebar search,
/// the sidebar held two blank cells and none of its eleven rows.
private struct SidebarSearchResultButton<Label: View>: View {
    @Environment(\.dismissSearch) private var dismissSearch

    let action: () -> Void
    @ViewBuilder var label: Label

    var body: some View {
        Button {
            dismissSearch()
            action()
        } label: {
            label
        }
        .buttonStyle(.plain)
    }
}

private struct SidebarListChrome: ViewModifier {
    @Binding var search: String
    let placement: SearchFieldPlacement

    func body(content: Content) -> some View {
        content
            .navigationTitle("Trawl")
            .searchable(text: $search, placement: placement, prompt: "Search Trawl")
    }
}

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(ArrServiceManager.self) private var arrServiceManager
    @Environment(SeerrServiceManager.self) private var seerrServiceManager
    @Environment(JellyfinServiceManager.self) private var jellyfinServiceManager
    @Environment(SABnzbdServiceManager.self) private var sabnzbdServiceManager
    @Environment(CleanuparrServiceManager.self) private var cleanuparrServiceManager
    @Environment(AppLockController.self) private var appLockController
    @Environment(InAppNotificationCenter.self) private var inAppNotificationCenter
    @Query private var servers: [ServerProfile]
    @Query private var arrProfiles: [ArrServiceProfile]
    @Query private var seerrProfiles: [SeerrServiceProfile]
    @Query private var jellyfinProfiles: [JellyfinServiceProfile]
    @Query private var sabnzbdProfiles: [SABnzbdServiceProfile]
    @Query private var cleanuparrProfiles: [CleanuparrServiceProfile]
    @State private var appServices: AppServices?
    @State private var disconnectedServices = AppServices.disconnected()
    @State private var connectionError: String?
    @State private var isConnecting = false
    @State private var isInWelcomeFlow = true
    @AppStorage("startupTab") private var startupTab: String = RootTab.library.displayName
    @AppStorage("themeOverride") private var themeOverride: ThemeOverride = .system
    @AppStorage("hapticsEnabled") private var hapticsEnabled = true
    @State private var selectedTab: RootTab = .library
    @State private var morePath: [MoreDestination] = []
    /// The iPhone Calendar tab's own stack.
    @State private var calendarPath: [MoreDestination] = []
    /// What the iPhone Library tab shows. Remembered, so it reopens where it was left.
    @AppStorage(LibraryScope.storageKey) private var libraryScope: LibraryScope = .all
    /// One navigation stack per promoted sidebar destination. They are kept apart
    /// rather than sharing `morePath` because they are separate tabs: switching from
    /// System to Settings and back should find System where you left it, exactly as
    /// switching between Series and Movies does.
    @State private var sidebarPaths: [RootTab: [MoreDestination]] = [:]
    /// Search-only leaves are detail roots, not pushes that can outlive the
    /// destination supplying their navigationDestination registration.
    @State private var sidebarSearchLeaves: [RootTab: MoreDestination] = [:]
    /// Pinned open. The iPad sidebar is the app's primary navigation, not a panel to
    /// be dismissed - and a collapsed one used to take the promoted destinations with
    /// it. It still yields automatically when the window gets narrow enough to turn
    /// the size class compact, which is the case where hiding it is correct.
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .all
    /// The visibility as last set while the app was in front.
    ///
    /// Leaving for the app switcher, iOS snapshots the backgrounded app at several
    /// multitasking sizes. At the narrow ones the split view hides its sidebar and
    /// writes `.detailOnly` into `sidebarVisibility`, so the app came back showing a
    /// full-width detail (seen on the Duo). Writes made off-screen don't count, and
    /// returning to the foreground puts this back.
    @State private var chosenSidebarVisibility: NavigationSplitViewVisibility = .all
    @State private var sidebarSearch = ""
    @State private var navigationSession = RootNavigationSession()
    /// Which title the library split views have open. Owned here rather than inside
    /// the lists because the content column and the detail column are two separate
    /// closures of one split view, and both need to read it.
    /// Which download the detail column is showing, when the sidebar chrome is up.
    @State private var downloadSelection: DownloadDetailSelection?
    @State private var blocklistSelection: ArrBlocklistView.BlocklistEntry?
    @State private var seriesSelection: ArrMergeKey?
    @State private var moviesSelection: ArrMergeKey?
    @State private var searchDetailDestination: ArrMediaDestination?
    @State private var indexerBrowser = ProwlarrIndexerBrowserState()
    @State private var downloadClientSelection = TrawlColumnSelection<MoreDestination>()
    @State private var downloadOrganizationSelection = TrawlColumnSelection<DownloadOrganizationDestination>()
    @State private var linkedApplicationSelection = TrawlColumnSelection<MoreDestination>()
    @State private var taskSelection = TrawlColumnSelection<MoreDestination>()
    @State private var subtitleSelection = TrawlColumnSelection<MoreDestination>()
    @State private var logSelection = TrawlColumnSelection<MoreDestination>()
    @State private var settingsSelection = TrawlColumnSelection<MoreDestination>()
    @State private var healthBrowser = ArrHealthBrowserState()
    @State private var updatesBrowser = ArrUpdatesBrowserState()
    @State private var backupsBrowser = ArrBackupsBrowserState()
    @State private var remotePathMappingBrowser = ArrRemotePathMappingBrowserState()
    @State private var cleanuparrBrowser = CleanuparrBrowserState()
    @State private var calendarSelection = TrawlColumnSelection<ArrMediaDestination>()
    @State private var missingSelection = TrawlColumnSelection<ArrWantedDestination>()
    @State private var qualityProfileBrowser = ArrQualityProfileBrowserState()
    @State private var qualityDefinitionBrowser = ArrQualityDefinitionBrowserState()
    @State private var namingBrowser = ArrNamingBrowserState()
    @State private var importLocationBrowser = ArrImportLocationBrowserState()
    @State private var requestBrowser = SeerrRequestBrowserState()
    @State private var issueBrowser = SeerrIssueBrowserState()
    @State private var userBrowser = UnifiedUserBrowserState()
    @State private var jellyfinLibraryBrowser = JellyfinLibraryBrowserState()
    @State private var jellyfinSessionBrowser = JellyfinSessionBrowserState()
    @State private var jellyfinPluginBrowser = JellyfinPluginBrowserState()
    @State private var rootFolderBrowser = ArrRootFolderBrowserState()
    @State private var diskSpaceBrowser = ArrDiskSpaceBrowserState()
    @State private var setupCheckBrowser = SetupCheckBrowserState()
    @State private var newsServerBrowser = SABnzbdNewsServerBrowserState()
    @State private var magnetDeepLink: MagnetDeepLink?
    @State private var pendingMagnetURL: String?  // holds URL during cold launch before services are ready
    @State private var pendingDeepLink: PendingDeepLink?  // holds deep link during welcome screen
    @State private var nzbDeepLink: NZBDeepLink?
    @State private var nzbStatusMessage: String?
    @State private var isSendingNZB = false
    @State private var showArrSetup = false
    @State private var setupTarget: SetupTarget?
    @State private var didEvaluateWelcomeState = false
    @State private var servicesTask: Task<Void, Never>?
    @State private var connectionRetryScheduler = ConnectionRetryScheduler()
    @State private var reachability = NetworkReachability()
    @State private var downloadsNavigator = DownloadsNavigator()
    @State private var jellyfinCredentialHandoff = JellyfinCredentialHandoff()
    #if os(macOS)
    @AppStorage("hasPromptedForMagnetHandler") private var hasPromptedForMagnetHandler = false
    @State private var showMagnetHandlerPrompt = false
    #endif
    @State private var hasSetStartupTab = false
    @State private var topBannerPadding: CGFloat = 100
    /// Only the iPhone's tab chrome ever hides; the sidebar bar reads this too, so it
    /// lives outside the platform gate and simply stays false on iPad and the Mac.
    @State private var isTabChromeHidden = false
    #if os(iOS)
    @Namespace private var notificationTransitionNamespace
    @State private var notificationWindowPresenter = InAppNotificationWindowPresenter()
    /// The measured width of the sidebar column, so the notification bar can be held
    /// inside it rather than running the width of the window.
    #endif
    /// Which sidebar sections the user has closed. Stored rather than defaulted so
    /// the choice survives a relaunch; see `expansionBinding(for:)`. Not iOS-only:
    /// the Mac draws the same sidebar.
    ///
    /// A newline-joined string because `AppStorage` holds no `Set`. The section's
    /// raw value is its title, which never contains a newline.
    @AppStorage("collapsedSidebarSections") private var collapsedSidebarSectionsRaw: String = ""

    private var collapsedSidebarSections: Set<String> {
        get { Set(collapsedSidebarSectionsRaw.split(separator: "\n").map(String.init)) }
        nonmutating set { collapsedSidebarSectionsRaw = newValue.sorted().joined(separator: "\n") }
    }
    #if DEBUG
    private var isPreview = false
    #endif

    var body: some View {
        Group {
            if shouldShowWelcomeScreen {
                welcomeScreen
            } else {
                tabContent
            }
        }
        .environment(connectionRetryScheduler)
        .environment(reachability)
        .environment(jellyfinCredentialHandoff)
        // `SyncService` and `TorrentService` are the only two service dependencies
        // not injected at the app root, because they come from `AppServices`, which
        // only exists once a qBittorrent server is configured. Every one of the 43
        // `@Environment(SyncService.self)` / `@Environment(TorrentService.self)`
        // reads in the app is non-optional, and a missing one is a *fatal* SwiftUI
        // assertion, not a degraded view - that is exactly what crashed the app in
        // N-02, four navigations deep, on a screen no test had ever opened.
        //
        // Injecting them here, with the same disconnected fallback `tabContent`
        // already uses, means no navigation path below this point can lose them.
        // The per-screen injections further down still win for their own subtrees;
        // this is the floor, not a replacement for them.
        .environment((appServices ?? disconnectedServices).syncService)
        .environment((appServices ?? disconnectedServices).torrentService)
        .preferredColorScheme(themeOverride.colorScheme)
        #if os(macOS)
        .frame(minHeight: 400)
        #endif
        .background(
            GeometryReader { geometry in
                Color.clear
                    .onAppear { topBannerPadding = geometry.safeAreaInsets.top + 44 + 8 }
                    .onChange(of: geometry.safeAreaInsets.top) { topBannerPadding = geometry.safeAreaInsets.top + 44 + 8 }
            }
            .ignoresSafeArea()
        )
        #if os(macOS)
        .overlay(alignment: .top) {
            if let banner = inAppNotificationCenter.currentBanner {
                InAppNotificationBanner(item: banner) {
                    inAppNotificationCenter.dismissCurrentBanner()
                } onTap: {
                    // Same entry point as every other presentation, so the two
                    // cannot drift: an action runs it, anything else opens history.
                    inAppNotificationCenter.activateCurrentBanner()
                }
                .padding(.top, topBannerPadding)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(1)
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: inAppNotificationCenter.currentBanner)
        #endif
        .sensoryFeedback(trigger: inAppNotificationCenter.currentBanner) { _, newValue in
            guard hapticsEnabled, let newBanner = newValue else { return nil }
            switch newBanner.style {
            case .error: return .error
            case .success: return .success
            case .progress: return nil
            }
        }
        // A sheet on the tab chrome only. The sidebar chrome opens the same content
        // as a popover from its bell - see `NotificationBellButton`.
        .sheet(isPresented: Binding(
            get: { usesNotificationSheet && inAppNotificationCenter.isPresentingRecentNotifications(asSheet: true) },
            set: { inAppNotificationCenter.isPresentingRecentNotifications = $0 }
        ), onDismiss: {
            // The sheet's Downloads session outlives the sheet. A screen left open in
            // it - Blocklist, Client Management, one reached from More's search - would
            // otherwise be what the bar's next tap reopens on, instead of the list.
            navigationSession.downloads.managementRoute = nil
        }) {
            // The sheet is presented at root, so the services its Needs Attention
            // section reads have to be handed to it explicitly.
            #if os(iOS)
            RecentNotificationsSheet(downloadsContent: compactDownloadsContent)
                .environment(inAppNotificationCenter)
                .environment((appServices ?? disconnectedServices).syncService)
                .environment(downloadsNavigator)
                .environment(\.navigateToSeriesTab) { go(to: .series) }
                .environment(\.navigateToMoviesTab) { go(to: .movies) }
                .environment(\.navigateToDownloadsTab) { go(to: .downloads) }
                // Only on the chrome that has Setup Check to select. Read here, at
                // the root, rather than inside the sheet: a `NavigationSplitView`'s
                // columns report themselves compact on iPad, so a size-class test
                // taken further in gets the wrong answer.
                .environment(
                    \.navigateToSetupCheck,
                    hSizeClass == .compact ? nil : { selectedTab = .setupCheck }
                )
                // On the sheet itself: the one inside the Downloads tab's content is
                // never read, since a TabView's tabs don't speak for the sheet.
                .presentationDragIndicator(.visible)
                .navigationTransition(.zoom(sourceID: notificationSheetTransitionID, in: notificationTransitionNamespace))
                // The zoom transition's vertical swipe competes with the sheet's
                // native pull-down dismissal. Keep the other zoom gestures.
                .navigationAllowDismissalGestures([
                    .swipeToGoBack,
                    .zoomEdgePanToDismiss,
                    .zoomPinchToDismiss,
                ])
            #endif
        }
        // Which chrome opened the panel, so the sheet and the popover each answer
        // only for their own - see `recentNotificationsOpenedAsSheet`.
        .onChange(of: inAppNotificationCenter.isPresentingRecentNotifications, initial: true) { _, isPresenting in
            inAppNotificationCenter.recentNotificationsOpenedAsSheet = isPresenting ? usesNotificationSheet : nil
        }
        #if os(iOS)
        // Crossing between the chromes changes where things live: Requests and
        // Downloads are sheet tabs on one and sidebar rows on the other. Rather than
        // re-present the sheet with a different set of tabs, it closes, and the
        // badges on the chrome that appears take over.
        .onChange(of: hSizeClass) { _, _ in
            // Only a change the user can see. The app switcher's off-screen snapshots
            // flip the size class too, and used to close the sheet behind them.
            guard scenePhase == .active else { return }
            inAppNotificationCenter.isPresentingRecentNotifications = false
        }
        #endif
        .sheet(item: $setupTarget) { target in
            switch target {
            case .qbittorrent:
                OnboardingSheet(serverProfile: activeServer, onComplete: { initializeServices() })
            case .sabnzbd:
                SABnzbdSetupSheet {
                    Task { await sabnzbdServiceManager.initialize(from: sabnzbdProfiles) }
                }
            case .sonarr:
                ArrSetupSheet(initialServiceType: .sonarr, onComplete: refreshArrConfiguration)
                    .environment(arrServiceManager)
            case .radarr:
                ArrSetupSheet(initialServiceType: .radarr, onComplete: refreshArrConfiguration)
                    .environment(arrServiceManager)
            case .prowlarr:
                ArrSetupSheet(initialServiceType: .prowlarr, onComplete: refreshArrConfiguration)
                    .environment(arrServiceManager)
            case .bazarr:
                ArrSetupSheet(initialServiceType: .bazarr, onComplete: refreshArrConfiguration)
                    .environment(arrServiceManager)
            case .seerr:
                SeerrSetupSheet(
                    existingProfile: seerrProfiles.first(where: { $0.isEnabled }) ?? seerrProfiles.first
                )
            case .jellyfin:
                JellyfinSetupSheet()
            case .cleanuparr:
                CleanuparrSetupSheet {
                    Task { await cleanuparrServiceManager.initialize(from: cleanuparrProfiles) }
                }
            }
        }
        .sheet(isPresented: $showArrSetup) {
            ArrSetupSheet(onComplete: refreshArrConfiguration)
                .environment(arrServiceManager)
        }
        .overlay {
            if appLockController.isLocked {
                AppLockView()
                    .transition(.opacity)
                    .zIndex(2)
            }
        }
        .animation(.easeOut(duration: 0.18), value: appLockController.isLocked)
        .onAppear {
            evaluateInitialWelcomeStateIfNeeded()

            if !hasSetStartupTab {
                selectedTab = Self.startupSelection(
                    stored: startupTab,
                    isCompact: hSizeClass == .compact,
                    scope: &libraryScope
                )
                hasSetStartupTab = true
            }
            #if os(iOS)
            notificationWindowPresenter.install(notificationCenter: inAppNotificationCenter)
            #endif
        }
        #if os(iOS)
        .onChange(of: scenePhase) { _, _ in
            notificationWindowPresenter.install(notificationCenter: inAppNotificationCenter)
        }
        #endif
        #if os(macOS)
        .alert("Handle Magnet Links?", isPresented: $showMagnetHandlerPrompt) {
            Button("Set as Default") { setAsDefaultMagnetHandler() }
            Button("Not Now", role: .cancel) { }
        } message: {
            Text("Would you like Trawl to open magnet: links automatically?")
        }
        #endif
        .onOpenURL { url in
            handleIncomingURL(url)
        }
        .onReceive(NotificationCenter.default.publisher(for: NotificationConstants.pushDeepLinkNotification)) { notification in
            // A tapped push routes through exactly the same handler as an external
            // link, so the two can't drift apart.
            guard let url = notification.object as? URL else { return }
            handleIncomingURL(url)
        }
        .onReceive(NotificationCenter.default.publisher(for: .trawlOpenSettings)) { _ in
            openSettingsFromShortcut()
        }
        .onReceive(NotificationCenter.default.publisher(for: .trawlQuickAction)) { notification in
            guard let rawValue = notification.object as? String,
                  let action = NotificationQuickAction(rawValue: rawValue) else { return }
            QuickActionRunner(
                arrServiceManager: arrServiceManager,
                jellyfinServiceManager: jellyfinServiceManager,
                sabnzbdServiceManager: sabnzbdServiceManager,
                torrentService: (appServices ?? disconnectedServices).torrentService,
                inAppNotificationCenter: inAppNotificationCenter
            ).perform(action)
        }
        .task(id: seerrProfilesSyncKey) {
            #if DEBUG
            guard !isPreview else { return }
            #endif
            evaluateInitialWelcomeStateIfNeeded()
            await seerrServiceManager.initialize(from: seerrProfiles)
        }
        .task(id: jellyfinProfilesSyncKey) {
            #if DEBUG
            guard !isPreview else { return }
            #endif
            evaluateInitialWelcomeStateIfNeeded()
            await jellyfinServiceManager.initialize(from: jellyfinProfiles)
        }
        .task(id: sabnzbdProfilesSyncKey) {
            #if DEBUG
            guard !isPreview else { return }
            #endif
            evaluateInitialWelcomeStateIfNeeded()
            await sabnzbdServiceManager.initialize(from: sabnzbdProfiles)
        }
        .task(id: cleanuparrProfilesSyncKey) {
            #if DEBUG
            guard !isPreview else { return }
            #endif
            evaluateInitialWelcomeStateIfNeeded()
            await cleanuparrServiceManager.initialize(from: cleanuparrProfiles)
        }
        .task(id: arrProfilesSyncKey) {
            #if DEBUG
            guard !isPreview else { return }
            #endif
            evaluateInitialWelcomeStateIfNeeded()
            if !servers.isEmpty {
                initializeServices()
            }
            await arrServiceManager.initialize(from: arrProfiles)
            // Keep the notification sheet's download issues current before it is
            // opened; Downloads speeds this up while that tab is on screen.
            arrServiceManager.startQueuePolling()
            // Fire-and-forget: `/series` and `/movie` are unpaged full-library
            // dumps, so this must never sit in front of the first frame. It just
            // means the Series and Movies tabs open with content instead of
            // starting the download on appear.
            arrServiceManager.prefetchLibraries()
            await arrServiceManager.refreshQueues()
        }
        .task(id: connectionRetryLoopKey) {
            #if DEBUG
            guard !isPreview else { return }
            #endif
            guard scenePhase == .active, !shouldShowWelcomeScreen else { return }
            await connectionRetryScheduler.start {
                await retryDisconnectedConnections()
            }
        }
        .task {
            #if DEBUG
            guard !isPreview else { return }
            #endif
            reachability.startMonitoring()
        }
        .onChange(of: reachability.pathGeneration) { _, _ in
            // The network moved under us. Watched instead of `isOffline` because the
            // transition worth reacting to includes the ones the flag never sees -
            // cellular handing over to Wi-Fi, or a VPN finally coming up, are both
            // satisfied-to-satisfied and both mean a retry is suddenly worth making.
            //
            // Nothing here gates on *being* reachable: a satisfied path is a hint to
            // try again, never a promise that a LAN server is behind it.
            guard !reachability.isOffline, scenePhase == .active, !shouldShowWelcomeScreen else { return }
            // Every failure counted so far was against the old path, so it says
            // nothing about this one - start the cadence and the evidence over
            // rather than making the user wait out a backoff earned somewhere else.
            appServices?.syncService.resetBackoff()
            Task { await retryDisconnectedConnections() }
        }
        .onChange(of: activeServerID) { _, newValue in
            appServices?.syncService.stopPolling()
            if newValue == nil {
                withAnimation(.snappy) {
                    appServices = nil
                    connectionError = nil
                    isConnecting = false
                }
            } else {
                initializeServices()
            }
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            appLockController.handleScenePhase(newPhase, old: oldPhase)
            if newPhase == .active, sidebarVisibility != chosenSidebarVisibility {
                sidebarVisibility = chosenSidebarVisibility
            }
            if newPhase == .background {
                servicesTask?.cancel()
                appServices?.syncService.stopPolling()
                sabnzbdServiceManager.stopPolling()
                arrServiceManager.stopQueuePolling()
            } else if newPhase == .active && !shouldShowWelcomeScreen {
                // iOS transitions scenePhase through .inactive in both directions
                // (.background → .inactive → .active), so checking `oldPhase == .background`
                // never matches. Restart whenever services are missing or polling died.
                let needsRestart = appServices == nil || appServices?.syncService.isPolling == false
                if needsRestart {
                    initializeServices()
                } else {
                    // Still polling, but possibly deep in a backoff it earned while
                    // the server was unreachable. Coming back to the app is the
                    // clearest signal there is that now is worth another try, so the
                    // next tick goes out at base cadence instead of up to a minute later.
                    appServices?.syncService.resetBackoff()
                }
                // Re-attempt service managers that failed to connect (e.g. VPN was off at launch).
                // These don't reset already-connected services - only retry disconnected ones.
                if !seerrServiceManager.isConnected && !seerrServiceManager.isConnecting && !seerrProfiles.isEmpty {
                    Task { await seerrServiceManager.initialize(from: seerrProfiles) }
                }
                if !jellyfinServiceManager.isConnected && !jellyfinServiceManager.isConnecting && !jellyfinProfiles.isEmpty {
                    Task { await jellyfinServiceManager.initialize(from: jellyfinProfiles) }
                }
                if !sabnzbdServiceManager.isConnected && !sabnzbdServiceManager.isConnecting && !sabnzbdProfiles.isEmpty {
                    Task { await sabnzbdServiceManager.initialize(from: sabnzbdProfiles) }
                } else if sabnzbdServiceManager.isConnected {
                    sabnzbdServiceManager.startPolling()
                }
                if !cleanuparrServiceManager.isConnected && !cleanuparrServiceManager.isConnecting && !cleanuparrProfiles.isEmpty {
                    Task { await cleanuparrServiceManager.initialize(from: cleanuparrProfiles) }
                }
                Task { await arrServiceManager.retryDisconnected() }
                arrServiceManager.startQueuePolling()
                // Covers returning to a tab that isn't Series or Movies - those two
                // refresh themselves on `.active`. Staleness-gated, so a quick trip
                // out of the app doesn't refetch anything.
                arrServiceManager.prefetchLibraries()
            }
        }
        .onChange(of: shouldShowWelcomeScreen) { _, isShowing in
            if !isShowing, let pending = pendingDeepLink {
                if let section = pending.downloadsSection {
                    downloadsNavigator.show(section)
                }
                go(to: pending.tab)
                pendingDeepLink = nil
            }
        }
        .onDisappear {
            appServices?.syncService.stopPolling()
            sabnzbdServiceManager.stopPolling()
            arrServiceManager.stopQueuePolling()
        }
    }

    private var welcomeScreen: some View {
        WelcomeFlowView(
            isInWelcomeFlow: $isInWelcomeFlow,
            setupTarget: $setupTarget,
            configuredServices: WelcomeServicesState(
                qbittorrent: activeServer != nil,
                sabnzbd: sabnzbdProfile != nil,
                sonarr: sonarrProfile != nil,
                radarr: radarrProfile != nil,
                prowlarr: prowlarrProfile != nil,
                bazarr: bazarrProfile != nil,
                seerr: seerrProfile != nil,
                jellyfin: jellyfinProfile != nil,
                cleanuparr: cleanuparrProfile != nil
            )
        )
    }

    // MARK: - Tab Content

    @ViewBuilder
    private var tabContent: some View {
        let services = appServices ?? disconnectedServices
        let unifiedActiveDownloadCount = services.syncService.activeTorrentCount + sabnzbdServiceManager.unpausedJobs.count
        Group {
            if hSizeClass == .compact {
                compactTabs(services: services, downloadBadge: unifiedActiveDownloadCount)
            } else {
                regularSidebar(services: services, downloadBadge: unifiedActiveDownloadCount)
            }
        }
        // The two chromes have different destinations: a narrow iPad window that
        // turns wide has no Library row to stay on, and one that turns narrow has no
        // Series or Downloads tab. Either way, land on the nearest equivalent.
        .onChange(of: hSizeClass) { _, newValue in
            if newValue == .compact {
                // Not into the Downloads sheet: a window resize is not a request to
                // open anything.
                if selectedTab == .downloads || selectedTab == .blocklist {
                    selectedTab = .library
                } else if !RootTab.compactTabs.contains(selectedTab) {
                    go(to: selectedTab)
                }
            } else if selectedTab == .library {
                selectedTab = libraryScope == .movies ? .movies : .series
            } else if selectedTab == .more {
                // Unfolding a Duo that was on More. The sidebar has no More row, but
                // it has a row for every screen More leads to, so stay on the one
                // that was open; More's own list has no equivalent, so it is Series.
                selectedTab = morePath.first.flatMap(RootTab.sidebarDestination(forMoreRoot:))
                    ?? RootTab.more.sidebarDestination
            }
        }
        .sheet(item: $magnetDeepLink) { link in
            AddTorrentSheet(initialMagnetURL: link.url)
                .environment(services.syncService)
                .environment(services.torrentService)
        }
        .alert(
            hasSABnzbdServer ? "Send to SABnzbd?" : "SABnzbd Not Set Up",
            isPresented: Binding(get: { nzbDeepLink != nil }, set: { if !$0 { nzbDeepLink = nil } }),
            presenting: nzbDeepLink
        ) { link in
            if hasSABnzbdServer {
                Button("Add") { send(link) }
                Button("Cancel", role: .cancel) { }
            } else {
                Button("OK", role: .cancel) { }
            }
        } message: { link in
            if hasSABnzbdServer {
                Text(link.displayName)
            } else {
                Text("Add a SABnzbd server in \(MoreDestination.sabnzbdSettings.userFacingPath) before adding an NZB.")
            }
        }
        .alert(
            "NZB",
            isPresented: Binding(get: { nzbStatusMessage != nil }, set: { if !$0 { nzbStatusMessage = nil } }),
            presenting: nzbStatusMessage
        ) { _ in
            Button("OK", role: .cancel) { }
        } message: { message in
            Text(message)
        }
    }

    // MARK: - Compact chrome (iPhone, and a narrow iPad window)

    /// The five-tab bar, unchanged. This is now the *only* thing `TabView` is
    /// responsible for: the iPad sidebar is built by hand below rather than being
    /// coaxed out of `.sidebarAdaptable`, so the promoted destinations and the
    /// `defaultVisibility` calls that used to hide them from this bar are gone.
    @ViewBuilder
    private func compactTabs(services: AppServices, downloadBadge: Int) -> some View {
        TabView(selection: $selectedTab) {
            Tab(value: RootTab.library) {
                NavigationStack {
                    LibraryTabView(
                        seriesSession: navigationSession.series,
                        moviesSession: navigationSession.movies,
                        scope: $libraryScope
                    )
                    .arrMediaNavigationDestinations()
                }
                .environment(arrServiceManager)
                .environment(services.syncService)
                .environment(services.torrentService)
                .environment(sabnzbdServiceManager)
            } label: {
                Label(RootTab.library.displayName, systemImage: RootTab.library.systemImage)
                    .accessibilityIdentifier(RootTab.library.navigationIdentifier)
            }

            // A tab of its own now. It used to be a sheet behind a toolbar button on
            // Series and Movies, which put the "has the new one aired yet?" check two
            // taps and a covered list away.
            Tab(value: RootTab.calendar) {
                moreStack(rootedAt: .calendar, path: $calendarPath, services: services)
                    .environment(\.calendarIsTabRoot, true)
            } label: {
                Label(RootTab.calendar.displayName, systemImage: RootTab.calendar.systemImage)
                    .accessibilityIdentifier(RootTab.calendar.navigationIdentifier)
            }

            Tab(value: RootTab.more) {
                moreStack(rootedAt: nil, path: $morePath, services: services)
            } label: {
                Label("More", systemImage: "ellipsis")
                    .accessibilityIdentifier(RootTab.more.navigationIdentifier)
            }

            // `.search` on every OS, not iOS 27's `.prominent`: `.prominent` only
            // styles the tab, and a `.search` tab gets that same look when no tab
            // claims `.prominent`. The bottom search field itself comes from
            // `searchTabActivatesSearch()` on the TabView below.
            Tab(value: RootTab.search, role: .search) {
                searchRoot(services: services)
                    #if os(iOS)
                    .searchTabCloseStaysOnSearch()
                    #endif
            } label: {
                Label("Search", systemImage: "magnifyingglass")
                    .accessibilityIdentifier(RootTab.search.navigationIdentifier)
            }

        }
        .tabViewStyle(.sidebarAdaptable)
        .searchTabActivatesSearch()
        // A backstop for any code that still assigns a sidebar destination - Series,
        // Downloads, Health - directly. The tab bar has no such tab, and a selection
        // it cannot show leaves the bar on nothing, so it is rerouted the way
        // `go(to:)` would have.
        .onChange(of: selectedTab) { _, newValue in
            guard !RootTab.compactTabs.contains(newValue) else { return }
            go(to: newValue)
        }

        #if os(iOS)
        .tabViewBottomAccessory(isEnabled: !isTabChromeHidden) {
            NotificationTabBarAccessory(showsDownloads: true)
                .environment(services.syncService)
                .environment(downloadsNavigator)
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .overlay(alignment: .bottom) {
            if !isTabChromeHidden {
                // Source view for the notification sheet zoom transition.
                // Lives in the main view hierarchy (not inside tabViewBottomAccessory)
                // because matched transitions can't resolve views bridged through the
                // liquid-glass tab bar. The view is rendered (non-zero opacity) so
                // SwiftUI registers its frame, but visually imperceptible.
                Rectangle()
                    .fill(Color.primary.opacity(0.001))
                    .frame(width: 320, height: 56)
                    .matchedTransitionSource(id: notificationSheetTransitionID, in: notificationTransitionNamespace)
                    .padding(.bottom, 96)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .environment(\.setTabChromeHidden) { isHidden in
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                isTabChromeHidden = isHidden
            }
        }
        #endif
        // Outermost on purpose, for the same reason `setTabChromeHidden` is: the
        // bottom accessory's content is resolved by a modifier applied further out
        // than the `TabView` itself, and it opens the Notifications sheet, the
        // Notification Settings hub and the configuration wizard - which route to
        // the two screens that read this value. Set inside the chain it would be a
        // coin toss whether those saw it, and a screen that wrongly believes it has
        // no tab bar presents a sheet where it should push.
        .environment(\.hasTabBarChrome, true)
    }

    // MARK: - Regular chrome (iPad)

    /// A sidebar that is always there.
    ///
    /// `.sidebarAdaptable` was doing this job and doing it conditionally: it offers a
    /// toggle that collapses the sidebar into a floating pill, that choice persists
    /// across launches, and the pill renders only the tabs with no `defaultVisibility`
    /// of their own - so the seven promoted destinations vanished with it. There is no
    /// API to hold that style open (`TabViewStyle` has `.sidebarAdaptable` and
    /// `.tabBarOnly`, and nothing in between), so the sidebar is built here instead.
    ///
    /// The width test is `hSizeClass`, which is what actually matters: a full-screen
    /// iPad is regular and gets the sidebar; the same iPad in a narrow Split View or
    /// Slide Over turns compact and gets the phone's tab bar, which is the right
    /// answer for that width rather than a squeezed sidebar.
    /// One split view with three columns - not a split view whose detail column holds
    /// another split view. The nested arrangement worked, but every level brought its
    /// own navigation bar and safe area, which showed as a band of empty space above
    /// the middle column. `sidebar | content | detail` is the shape iPadOS actually
    /// provides, and a `NavigationLink` in the content column routes into the detail
    /// column without any of that.
    ///
    /// Portrait is left to SwiftUI. Three columns do not fit in 1032pt, so it moves
    /// the sidebar behind a "Show Sidebar" button and shows list and detail side by
    /// side - which is a better trade at that width than a permanently visible
    /// sidebar squeezing both. An earlier version special-cased portrait into two
    /// columns to keep the sidebar pinned; that is gone, and the button is fine.
    @ViewBuilder
    private func regularSidebar(services: AppServices, downloadBadge: Int) -> some View {
        threeColumnLayout(services: services, downloadBadge: downloadBadge)
        // Leaving Search drops whatever it had open in the detail pane.
        //
        // In the content column `SearchView` is deliberately bare and pushes through
        // `.navigationDestination(item:)`, so a tapped result is a push into the
        // split view's detail column. Change sidebar destination and the content
        // column stops rendering `searchRoot` - which takes that
        // `navigationDestination` out of the hierarchy while the item driving it is
        // still set and the pane is still pushed. SwiftUI then has a push it cannot
        // resolve and paints its placeholder: a lone warning triangle, stuck over
        // every destination you visit next until Search is opened again.
        //
        // Attached here so every route that assigns `selectedTab` is covered, not
        // just the sidebar's own binding.
        .onChange(of: selectedTab) { _, newValue in
            if newValue != .search { searchDetailDestination = nil }
        }
        #if os(iOS)
        .environment(\.setTabChromeHidden) { isHidden in
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                isTabChromeHidden = isHidden
            }
        }
        #endif
    }

    /// Three columns, for the destinations that are a list of things you open.
    private func threeColumnLayout(services: AppServices, downloadBadge: Int) -> some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { sidebarVisibility },
            set: { newValue in
                sidebarVisibility = newValue
                if scenePhase == .active { chosenSidebarVisibility = newValue }
            }
        )) {
            sidebarColumn(services: services, downloadBadge: downloadBadge)
        } content: {
            contentColumn(for: selectedTab, services: services)
                .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 480)
        } detail: {
            detailColumn(for: selectedTab, services: services)
                .navigationSplitViewColumnWidth(min: 340, ideal: 420)
        }
        .navigationSplitViewStyle(.balanced)
        .environment(\.selectLibraryTitle, selectLibraryTitle)
        .environment(\.openMediaInSearch, openMediaInSearch)
        .environment(\.selectDownload, selectDownload)
    }

    /// The sidebar column, with the notification bell in its toolbar.
    ///
    /// The bell replaced a notification bar pinned beneath the list. That bar's job -
    /// saying what needs you - is done here by the badges on the rows themselves, so
    /// what was left for it was the log and the actions, which a popover holds better
    /// than a strip squeezed under thirty rows.
    private func sidebarColumn(services: AppServices, downloadBadge: Int) -> some View {
        sidebarList(downloadBadge: downloadBadge)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    NotificationBellButton {
                        notificationPanel(services: services)
                    }
                    .environment(services.syncService)
                }
            }
            .refreshesConfigurationAudit(forContextualBanner: true)
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 300)
    }

    /// The sidebar's own list. Searchable, which is the point: it replaces More's
    /// search field, and it filters destinations by name rather than making the user
    /// remember which hub a screen lives under.
    private func sidebarList(downloadBadge: Int) -> some View {
        // `List`'s single-selection initialiser takes an *optional* binding on iOS,
        // while `selectedTab` is never nil - the app always has a destination open.
        // The setter ignores a nil write rather than inventing an "SwiftUI selects
        // nothing" state the rest of the app has no representation for.
        let selection = Binding<RootTab?>(
            get: { selectedTab },
            set: {
                guard !isSidebarNavigationBlockedByEditing, let newValue = $0 else { return }
                selectedTab = newValue
            }
        )

        return sidebarListContent(selection: selection, downloadBadge: downloadBadge)
            .disabled(isSidebarNavigationBlockedByEditing)
            .modifier(SidebarListChrome(search: $sidebarSearch, placement: sidebarSearchPlacement))
    }

    private func sidebarListContent(
        selection: Binding<RootTab?>,
        downloadBadge: Int
    ) -> some View {
        List(selection: selection) {
            if isSearchingSidebar {
                sidebarSearchResults
            } else {
                ForEach(SidebarSection.allCases) { section in
                    Section(isExpanded: expansionBinding(for: section)) {
                        ForEach(section.rows, id: \.self) { row in
                            sidebarRow(row, badge: sidebarBadge(for: row, downloadBadge: downloadBadge))
                        }
                    } header: {
                        Text(section.title)
                    }
                }
            }
        }
    }

    private var sidebarSearchPlacement: SearchFieldPlacement {
        #if os(macOS)
        .sidebar
        #else
        .navigationBarDrawer(displayMode: .always)
        #endif
    }

    /// Whether a section is open, remembered across launches.
    ///
    /// Thirty rows is a lot to re-collapse every launch, and a section someone has
    /// closed is a statement about what they use rather than transient view state.
    /// Stored as the set of *collapsed* sections so the default - a fresh install,
    /// with nothing stored - is everything open.
    private func expansionBinding(for section: SidebarSection) -> Binding<Bool> {
        Binding(
            get: { !collapsedSidebarSections.contains(section.rawValue) },
            set: { isExpanded in
                var collapsed = collapsedSidebarSections
                if isExpanded {
                    collapsed.remove(section.rawValue)
                } else {
                    collapsed.insert(section.rawValue)
                }
                collapsedSidebarSections = collapsed
            }
        )
    }

    private var isSearchingSidebar: Bool {
        !sidebarSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Keep the current detail alive until its staged configuration is saved or cancelled.
    private var isSidebarNavigationBlockedByEditing: Bool {
        qualityDefinitionBrowser.isEditingDefinition ||
        indexerBrowser.prowlarrViewModel?.isEditingConfiguration == true ||
        namingBrowser.isEditingFileHandling
    }

    /// The sidebar's search results.
    ///
    /// Deliberately the *same* index More searches, rather than a filter over the
    /// eleven sidebar rows. On iPad the sidebar's field is the only search there is -
    /// More, which used to own one, is not in this chrome - so narrowing it to
    /// destination names would have lost every screen that is not itself a sidebar
    /// row: quality profiles, root folders, remote path mappings, news servers. The
    /// whole point of searching is to reach those without knowing which hub they
    /// live under.
    @ViewBuilder
    private var sidebarSearchResults: some View {
        let query = sidebarSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = MoreSearchIndex.results(for: query)

        if results.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            Section("Results") {
                ForEach(results) { entry in
                    SidebarSearchResultButton {
                        open(entry)
                    } label: {
                        MoreSearchResultRow(entry: entry)
                    }
                }
            }
        }
    }

    /// Opens a search result on the hub that owns it.
    ///
    /// A leaf with no sidebar row becomes its owner's detail root. A push here can
    /// survive removal of the owner and cover the next destination's detail pane.
    /// Clearing the text is not the same as leaving search. `dismissSearch` is what
    /// puts the sidebar's own rows back, and `SidebarSearchResultButton` is where it
    /// is called from - see that type for why it cannot be called from here.
    private func open(_ entry: MoreSearchIndexEntry) {
        guard !isSidebarNavigationBlockedByEditing else { return }
        sidebarSearch = ""

        guard let destination = entry.destination else {
            // Index entries with no destination are Downloads-tab routes. Queue the
            // route first; DownloadsView applies it on arrival, exactly as More's own
            // results do.
            if entry.downloadsRoute == .blocklist {
                selectedTab = .blocklist
                return
            }
            if let route = entry.downloadsRoute {
                downloadsNavigator.show(route)
            }
            selectedTab = .downloads
            return
        }

        let owner = RootTab.owningSidebarDestination(for: destination, category: entry.category)
        selectedTab = owner
        sidebarSearchLeaves[owner] = owner.moreRoot == destination ? nil : destination
        pathBinding(for: owner).wrappedValue = []
    }

    /// The count a sidebar row carries. In this chrome a place that needs you says so
    /// on its own row - on the tab chrome the notification bar says it instead.
    private func sidebarBadge(for row: RootTab, downloadBadge: Int) -> Int {
        switch row {
        case .downloads: downloadBadge
        case .requests: seerrServiceManager.pendingRequests.count
        default: 0
        }
    }

    private func sidebarBadgeDescription(for row: RootTab, count: Int) -> String {
        guard count > 0 else { return "" }
        switch row {
        case .requests: return "\(count) waiting"
        case .downloads: return "\(count) active"
        default: return "\(count)"
        }
    }

    /// A sidebar row, or nothing when the search field excludes it.
    @ViewBuilder
    private func sidebarRow(_ destination: RootTab, badge: Int = 0) -> some View {
        if sidebarSearchMatches(destination) {
            Label(destination.displayName, systemImage: destination.systemImage)
                .badge(badge)
                // The badge is drawn but not read out, so VoiceOver gets the count here.
                .accessibilityValue(sidebarBadgeDescription(for: destination, count: badge))
                .tag(destination)
                .id(destination)
                .accessibilityIdentifier(destination.navigationIdentifier)
        }
    }

    private func sidebarSearchMatches(_ destination: RootTab) -> Bool {
        let query = sidebarSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return destination.displayName.localizedCaseInsensitiveContains(query)
    }

    /// The middle column: the list for whichever destination is selected.
    ///
    /// Each of these registers its own `navigationDestination`, and that is fine
    /// here - a link tapped in this column is routed by the split view into the
    /// detail column beside it.
    @ViewBuilder
    private func contentColumn(for destination: RootTab, services: AppServices) -> some View {
        switch destination {
        case .downloads:
            downloadsRoot(services: services, detailSelection: $downloadSelection)
        case .blocklist:
            ArrBlocklistView(detailSelection: $blocklistSelection)
                .environment(arrServiceManager)
                .environment(\.sidebarNavigationColumn, NavigationSplitViewColumn.content)
                .environment(\.hasDetailPane, true)
        case .series:
            SonarrSeriesListView(
                detailSelection: $seriesSelection,
                session: navigationSession.series
            )
                .environment(arrServiceManager)
                .environment(services.syncService)
                .environment(services.torrentService)
                .environment(sabnzbdServiceManager)
        case .movies:
            RadarrMovieListView(
                detailSelection: $moviesSelection,
                session: navigationSession.movies
            )
                .environment(arrServiceManager)
                .environment(services.syncService)
                .environment(services.torrentService)
                .environment(sabnzbdServiceManager)
        case .indexers:
            moreStack(
                rootedAt: .prowlarrIndexers,
                path: pathBinding(for: .indexers),
                services: services,
                presentation: .contentColumn
            )
            .environment(indexerBrowser)
        case .downloadClients, .downloadOrganization, .newsServers, .linkedApplications, .qualityProfiles, .qualityDefinitions, .naming, .tasks, .requests,
             .issues, .calendar, .missing, .users, .jellyfinLibraries, .jellyfinSessions, .jellyfinPlugins, .rootFolders, .libraryImport, .manualImport,
             .subtitles, .logs, .settings, .health, .diskSpace, .updates, .backups, .remotePaths, .cleanuparr, .setupCheck:
            nativeSidebarColumn(for: destination, services: services, column: .content)
        case .search:
            // `.contentColumn`, because this column *is* inside the split view's
            // navigation container. SearchView's own `NavigationStack` nested here
            // took its search field with it - `.searchable` puts the field in its
            // container's bar, and the nested stack's bar is not the one this column
            // draws, so Search had no field at all on iPad.
            searchRoot(services: services, presentation: .contentColumn)
        default:
            moreStack(
                rootedAt: destination.moreRoot,
                path: pathBinding(for: destination),
                services: services,
                presentation: .contentColumn
            )
        }
    }

    /// Opens a title in the library column's detail pane.
    ///
    /// Installed only on the three-column layout, which is the only place a detail
    /// pane exists. A cast sheet that offers "and they were also in this" has to land
    /// somewhere: on iPhone it pushes, because the screen you are on is the whole
    /// window; here the list is still beside you, so the right move is to change what
    /// the pane is showing rather than to stack a third title on top of the second.
    private var selectLibraryTitle: ((ArrMergeKey) -> Void)? {
        { key in
            switch key.serviceType {
            case .sonarr:
                seriesSelection = key
                selectedTab = .series
            case .radarr:
                moviesSelection = key
                selectedTab = .movies
            case .prowlarr, .bazarr:
                break
            }
        }
    }

    private var openMediaInSearch: ((ArrMediaDestination) -> Void)? {
        { dest in
            searchDetailDestination = dest
            selectedTab = .search
        }
    }

    /// Same reasoning as `selectLibraryTitle`: with the lists still beside you,
    /// opening a download means showing it in the Downloads tab, not stacking a
    /// torrent on top of the film whose card you tapped it from.
    private var selectDownload: ((DownloadDetailSelection) -> Void)? {
        { selection in
            downloadSelection = selection
            selectedTab = .downloads
        }
    }

    /// The detail column: what a selection from the middle column opens into.
    ///
    /// The library destinations put a placeholder here and let their own pushes fill
    /// it. The More-derived screens need a real `NavigationStack` bound to their
    /// path, because they are also navigated to programmatically - by the
    /// `navigateToX` environment actions and by deep links - and an `append` only
    /// arrives somewhere if a stack is driving that path.
    @ViewBuilder
    private func detailColumn(for destination: RootTab, services: AppServices) -> some View {
        if let leaf = sidebarSearchLeaves[destination] {
            sidebarSearchDetail(for: destination, leaf: leaf, services: services)
        } else {
        switch destination {
        case .downloads:
            // Rendered as this column's *root*, keyed by the selection - never pushed
            // into it. A push from the content column survives a change of sidebar
            // destination, so a download opened here used to still be sitting on top
            // of the detail column after switching to Series or Search.
            switch downloadSelection {
            case .torrent(let hash):
                TorrentDetailView(torrentHash: hash)
                    .id(hash)
                    .environment(services.syncService)
                    .environment(services.torrentService)
            case .sabJob(let id, let name):
                SABnzbdJobDetailView(jobID: id, fallbackName: name)
                    .id(id)
                    .environment(sabnzbdServiceManager)
            case .arrMedia(let destination):
                // An import-issue row opens the film or series that owns it, because
                // that is where the issue is actually resolved. `ArrMediaDetailPane`
                // builds the same view model a push would, seeded from the app-wide
                // library cache, so the pane resolves its id immediately.
                ArrMediaDetailPane(destination: destination)
                    .id(destination)
                    .environment(arrServiceManager)
                    .environment(services.syncService)
            case nil:
                listDetailPlaceholder("Select a download", systemImage: "tray.and.arrow.down")
            }
        case .blocklist:
            if let blocklistSelection {
                ArrBlocklistDetailView(entry: blocklistSelection) {
                    await arrServiceManager.removeBlocklistItem(blocklistSelection.instanced)
                    let rows = blocklistSelection.source == .sonarr
                        ? arrServiceManager.sonarrBlocklist
                        : arrServiceManager.radarrBlocklist
                    let didRemove = !rows.contains { $0.id == blocklistSelection.id }
                    if didRemove { self.blocklistSelection = nil }
                    return didRemove
                }
                .id(blocklistSelection.id)
                .environment(\.isDetailPane, true)
            } else {
                listDetailPlaceholder("Select a blocked release", systemImage: "hand.raised.slash")
            }
        case .series:
            // A detail view builds its own view model from the service manager -
            // the same thing `arrMediaNavigationDestinations` does for every pushed
            // Arr detail - so the detail column does not need a handle on the list's.
            if let seriesSelection {
                SonarrSeriesDetailView(
                    mergeKey: seriesSelection,
                    viewModel: SonarrViewModel(
                        serviceManager: arrServiceManager,
                        // Seeded from the app-wide library cache, exactly as
                        // `arrMediaNavigationDestinations` seeds every pushed Arr
                        // detail. A bare view model starts with an empty library, so
                        // the detail cannot resolve its merge key and renders
                        // "Series Not Found" until its own fetch lands.
                        preloadedSeries: arrServiceManager.calendarViewModel?.sonarrSeries ?? [],
                        jellyfinManager: jellyfinServiceManager
                    )
                )
                .id(seriesSelection)
                .environment(services.syncService)
            } else {
                listDetailPlaceholder("Select a series", systemImage: ServiceIdentity.sonarr.tabSystemImage)
            }
        case .movies:
            if let moviesSelection {
                RadarrMovieDetailView(
                    mergeKey: moviesSelection,
                    viewModel: RadarrViewModel(
                        serviceManager: arrServiceManager,
                        preloadedMovies: arrServiceManager.calendarViewModel?.radarrMovies ?? [],
                        jellyfinManager: jellyfinServiceManager
                    )
                )
                .id(moviesSelection)
                .environment(services.syncService)
            } else {
                listDetailPlaceholder("Select a movie", systemImage: ServiceIdentity.radarr.tabSystemImage)
            }
        case .indexers:
            ProwlarrIndexerListView(showsSelectedIndexer: true)
                .environment(indexerBrowser)
                .environment(arrServiceManager)
        case .downloadClients, .downloadOrganization, .newsServers, .linkedApplications, .qualityProfiles, .qualityDefinitions, .naming, .tasks, .requests,
             .issues, .calendar, .missing, .users, .jellyfinLibraries, .jellyfinSessions, .jellyfinPlugins, .rootFolders, .libraryImport, .manualImport,
             .subtitles, .logs, .settings, .health, .diskSpace, .updates, .backups, .remotePaths, .cleanuparr, .setupCheck:
            nativeSidebarColumn(for: destination, services: services, column: .detail)
        case .search:
            listDetailPlaceholder("Search Trawl", systemImage: "magnifyingglass")
        default:
            moreStack(
                rootedAt: destination.moreRoot,
                path: pathBinding(for: destination),
                services: services,
                presentation: .detailColumn
            )
        }
        }
    }

    private func sidebarSearchDetail(for owner: RootTab, leaf: MoreDestination, services: AppServices) -> some View {
        moreStack(rootedAt: leaf, path: pathBinding(for: owner), services: services)
            .environment(\.sidebarNavigationColumn, nil)
            .environment(\.hasDetailPane, false)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        sidebarSearchLeaves[owner] = nil
                        pathBinding(for: owner).wrappedValue = []
                    } label: {
                        Label("Back", systemImage: "chevron.backward")
                    }
                }
            }
    }

    /// Each affected screen is instantiated once per native column, with only its
    /// selection (and any shared live model) owned above the split view.
    private func nativeSidebarColumn(
        for destination: RootTab,
        services: AppServices,
        column: NavigationSplitViewColumn
    ) -> some View {
        moreStack(
            rootedAt: destination.moreRoot,
            path: pathBinding(for: destination),
            services: services,
            presentation: column == .detail ? .stack : .contentColumn
        )
        .environment(\.sidebarNavigationColumn, column)
        .environment(\.hasDetailPane, column == .content)
        .environment(moreColumnSelection(for: destination))
        .environment(downloadOrganizationSelection)
        .environment(calendarSelection)
        .environment(missingSelection)
        .environment(qualityProfileBrowser)
        .environment(qualityDefinitionBrowser)
        .environment(namingBrowser)
        .environment(importLocationBrowser)
        .environment(healthBrowser)
        .environment(updatesBrowser)
        .environment(backupsBrowser)
        .environment(remotePathMappingBrowser)
        .environment(cleanuparrBrowser)
        .environment(requestBrowser)
        .environment(issueBrowser)
        .environment(userBrowser)
        .environment(jellyfinLibraryBrowser)
        .environment(jellyfinSessionBrowser)
        .environment(jellyfinPluginBrowser)
        .environment(rootFolderBrowser)
        .environment(diskSpaceBrowser)
        .environment(setupCheckBrowser)
        .environment(newsServerBrowser)
        .id(destination)
    }

    private func moreColumnSelection(for destination: RootTab) -> TrawlColumnSelection<MoreDestination>? {
        switch destination {
        case .downloadClients: downloadClientSelection
        case .linkedApplications: linkedApplicationSelection
        case .tasks: taskSelection
        case .subtitles: subtitleSelection
        case .logs: logSelection
        case .settings: settingsSelection
        default: nil
        }
    }

    /// One path per destination. `.more` keeps `morePath` so the compact chrome and
    /// any deep link that targets it stay pointed at the same array.
    private func pathBinding(for destination: RootTab) -> Binding<[MoreDestination]> {
        destination == .more ? $morePath : sidebarPath(for: destination)
    }

    /// Whether the notification sheet is presented as a sheet: the tab chrome only.
    private var usesNotificationSheet: Bool {
        #if os(iOS)
        hSizeClass == .compact
        #else
        false
        #endif
    }

    /// The notification panel as the sidebar chrome shows it: a popover from the
    /// sidebar's bell, holding only Alerts and Actions.
    private func notificationPanel(services: AppServices) -> some View {
        RecentNotificationsSheet()
            .environment(inAppNotificationCenter)
            .environment(services.syncService)
            .environment(downloadsNavigator)
            .environment(\.navigateToSeriesTab) { go(to: .series) }
            .environment(\.navigateToMoviesTab) { go(to: .movies) }
            .environment(\.navigateToDownloadsTab) { go(to: .downloads) }
            // Always available here: the sidebar has Setup Check to select.
            .environment(\.navigateToSetupCheck) { selectedTab = .setupCheck }
    }

    /// Downloads as the notification sheet's section on the tab chrome, which has no
    /// Downloads tab. The same view and session the tab used, so the list keeps its
    /// filter and scroll between openings.
    private var compactDownloadsContent: AnyView? {
        #if os(iOS)
        guard hSizeClass == .compact else { return nil }
        return AnyView(
            downloadsRoot(services: appServices ?? disconnectedServices)
                .arrMediaNavigationDestinations()
                .environment(\.navigateToSeriesTab) { go(to: .series) }
                .environment(\.navigateToMoviesTab) { go(to: .movies) }
                // It is the tab chrome's Downloads, so it behaves like one: pushes,
                // rather than the sidebar's select-into-a-column.
                .environment(\.hasTabBarChrome, true)
        )
        #else
        return nil
        #endif
    }

    private func downloadsRoot(
        services: AppServices,
        detailSelection: Binding<DownloadDetailSelection?>? = nil
    ) -> some View {
        DownloadsView(
            detailSelection: detailSelection,
            session: navigationSession.downloads
        )
            .environment(services)
            .environment(services.syncService)
            .environment(services.torrentService)
            .environment(arrServiceManager)
            .environment(sabnzbdServiceManager)
            .environment(downloadsNavigator)
    }

    /// Shared by the compact Search tab and the regular chrome's middle column, which
    /// need different navigation containers - hence the parameter. The tab is the root
    /// of its own stack; the column is already inside the split view's.
    private func searchRoot(
        services: AppServices,
        presentation: SearchView.Presentation = .stack
    ) -> some View {
        SearchView(
            presentation: presentation,
            programmaticDestination: $searchDetailDestination,
            session: navigationSession.search
        )
            .environment(arrServiceManager)
            .environment(services.syncService)
            .environment(services.torrentService)
    }


    private func sidebarPath(for destination: RootTab) -> Binding<[MoreDestination]> {
        Binding(
            get: { sidebarPaths[destination] ?? [] },
            set: { sidebarPaths[destination] = $0 }
        )
    }

    /// One `MoreView` stack, wired identically wherever it is rooted.
    ///
    /// The tab bar's More and each of the sidebar's promoted destinations are the
    /// same view with a different root, so the long environment chain below is
    /// written once. It used to sit inline on the More tab; duplicating it seven
    /// times for the sidebar would have been seven chances for one screen to be
    /// missing an injection nothing catches until someone navigates into it.
    @ViewBuilder
    private func moreStack(
        rootedAt root: MoreDestination?,
        path: Binding<[MoreDestination]>,
        services: AppServices,
        presentation: MoreView.Presentation = .stack
    ) -> some View {
        MoreView(
            appServices: appServices,
            path: path,
            isQBittorrentConnecting: isConnecting,
            onRetryQBittorrent: { initializeServices() },
            root: root,
            presentation: presentation
        )
            // `AppServices` itself, not just the services hanging off it. The
            // qBittorrent RSS screens read it out of the environment, and reaching
            // them through here - the sidebar's qBittorrent row, or More on iPhone -
            // used to trap on a missing observable, because only `downloadsRoot`
            // was injecting it.
            .environment(services)
            .environment(services.syncService)
            .environment(services.torrentService)
            .environment(arrServiceManager)
            .environment(sabnzbdServiceManager)
            .environment(cleanuparrServiceManager)
            .environment(downloadsNavigator)
            .environment(\.navigateToSeriesTab) { go(to: .series) }
            .environment(\.navigateToMoviesTab) { go(to: .movies) }
            .environment(\.navigateToDownloadsTab) { go(to: .downloads) }
            // Settings destinations route by chrome - see `openSettings`.
            .environment(\.navigateToQbittorrentSettings) { openSettings(.qbittorrentSettings, from: path) }
            .environment(\.navigateToSABnzbdSettings) { openSettings(.sabnzbdSettings, from: path) }
            .environment(\.navigateToSonarrSettings) { openSettings(.sonarrSettings, from: path) }
            .environment(\.navigateToRadarrSettings) { openSettings(.radarrSettings, from: path) }
            .environment(\.navigateToProwlarrSettings) { openSettings(.prowlarrSettings, from: path) }
            .environment(\.navigateToBazarrSettings) { openSettings(.bazarrSettings, from: path) }
            .environment(\.navigateToSeerrSettings) { openSettings(.seerrSettings, from: path) }
            .environment(\.navigateToSeerrIssues) { path.wrappedValue.append(.seerrIssues) }
            .environment(\.navigateToJellyfinSettings) { openSettings(.jellyfinSettings, from: path) }
            .environment(\.navigateToCleanuparrSettings) { openSettings(.cleanuparrSettings, from: path) }
            .environment(\.navigateToSettings) { openSettings(nil, from: path) }
    }

    /// Takes the user to a settings screen, by whichever route the chrome provides.
    ///
    /// On the tab chrome this pushes onto `path` - the stack this copy is driving,
    /// and deliberately not `morePath`, because on iPad those are different arrays
    /// and a push onto the wrong one lands on a stack nobody is looking at.
    ///
    /// On the sidebar chrome pushing is wrong twice over. Settings is a destination
    /// of its own there, so pushing it inside Media Server buried a second copy of it
    /// under a screen it has nothing to do with. And the service-specific
    /// destinations were being appended to stacks that register no
    /// `navigationDestination` for them - Library Management → Jellyfin Libraries →
    /// "Open Settings" appended `.jellyfinSettings` to Library Management's path and
    /// nothing happened at all. So the sidebar route changes destination instead, and
    /// puts the requested screen on Settings' own stack.
    private func openSettings(_ destination: MoreDestination?, from path: Binding<[MoreDestination]>) {
        #if os(iOS)
        guard hSizeClass == .regular else {
            path.wrappedValue.append(destination ?? .settings)
            return
        }
        showSettings(destination)
        #else
        showSettings(destination)
        #endif
    }

    /// Puts the sidebar chrome on Settings, showing the requested service in its
    /// detail pane.
    ///
    /// Settings is a native split view here, so the service screens are a *selection*
    /// rather than a push: appending to Settings' stack would have pushed the screen
    /// over the list column beside the pane it belongs in.
    private func showSettings(_ destination: MoreDestination?) {
        sidebarPath(for: .settings).wrappedValue = []
        settingsSelection.selection = destination
        selectedTab = .settings
    }

    /// Opens Settings when triggered from the menu bar shortcut (⌘,), adapting
    /// to whether the current chrome uses the sidebar or the compact More tab.
    private func openSettingsFromShortcut() {
        #if os(iOS)
        if hSizeClass == .regular {
            showSettings(nil)
        } else {
            selectedTab = .more
            morePath = [.settings]
        }
        #else
        showSettings(nil)
        #endif
    }

    /// Takes the user to a destination by whatever route the current chrome has.
    ///
    /// Everything that means "go to Series" or "go to Downloads" comes through here,
    /// because the two chromes no longer have the same tabs. The sidebar has a row
    /// for every destination. The iPhone tab bar has Library (Series and Movies,
    /// switched by its title), Calendar, More and Search: Downloads opens in the
    /// notification sheet, and anything else is pushed inside More.
    private func go(to destination: RootTab) {
        #if os(iOS)
        if hSizeClass == .compact {
            if let mapped = RootTab.compactTab(for: destination) {
                if let scope = mapped.scope { libraryScope = scope }
                selectedTab = mapped.tab
            } else if destination == .downloads {
                inAppNotificationCenter.showDownloads()
            } else if destination == .blocklist {
                // Blocklist is a Downloads screen on the phone.
                downloadsNavigator.show(.blocklist)
                inAppNotificationCenter.showDownloads()
            } else if let root = destination.moreRoot {
                morePath = [root]
                selectedTab = .more
            } else {
                selectedTab = .more
            }
            return
        }
        #endif
        selectedTab = destination.sidebarDestination
    }

    /// The tab to open on launch.
    ///
    /// Stored as a display name, from when the setting offered the old tab bar.
    /// Series and Movies become Library with that scope; Downloads, which is not a
    /// tab any more, becomes Library. The sidebar has no Library row, so there it is
    /// Series, as it always was for a library-first start.
    static func startupSelection(stored: String, isCompact: Bool, scope: inout LibraryScope) -> RootTab {
        let name = stored == "Torrents" ? RootTab.downloads.displayName : stored
        let tab = RootTab.allCases.first { $0.displayName == name } ?? .library
        guard isCompact else { return tab.sidebarDestination }
        if let mapped = RootTab.compactTab(for: tab) {
            if let newScope = mapped.scope { scope = newScope }
            return mapped.tab
        }
        return .library
    }

    /// Where a `trawl://` host leads. `nil` for hosts the app does not know.
    static func deepLinkTarget(host: String) -> RootTab? {
        switch host {
        case "torrents", "downloads": .downloads
        case "calendar": .calendar
        case "health": .health
        case "seerr-requests": .requests
        case "seerr-issue", "seerr-issues": .issues
        case "series": .series
        case "movies": .movies
        case "library": .library
        case "search": .search
        case "missing", "wanted": .missing
        case "settings": .settings
        case "setup-check": .setupCheck
        default: nil
        }
    }

    /// Single entry point for every URL that reaches the app - external links,
    /// opened files, and tapped push notifications.
    private func handleIncomingURL(_ url: URL) {
        // NZBs arrive as a file the system hands us ("Open in Trawl" from Files
        // or Safari's download tray), or as an http(s) link to a .nzb. Neither
        // has a scheme of its own, so they're matched before the switch.
        if let nzb = NZBDeepLink(openedURL: url) ?? NZBDeepLink(trawlURL: url) {
            nzbDeepLink = nzb
            return
        }

        switch url.scheme?.lowercased() {
        case "magnet":
            if appServices != nil {
                magnetDeepLink = MagnetDeepLink(url: url.absoluteString)
            } else {
                pendingMagnetURL = url.absoluteString
            }
        case "trawl":
            let host = url.host?.lowercased() ?? ""
            // A pending-request push exists to get a decision, so it opens the
            // notification sheet's Requests tab rather than the management list.
            // Browsing every request is a different intent and is a destination of
            // its own.
            //
            // In the sidebar chrome, Requests is a row with its waiting requests at the
            // top, so the push opens that instead.
            if host == "seerr-requests", !shouldShowWelcomeScreen, usesNotificationSheet {
                inAppNotificationCenter.showRecentNotifications(on: .requests)
                return
            }
            guard let target = Self.deepLinkTarget(host: host) else { return }
            let section = target == .downloads ? Self.downloadsSection(from: url) : nil
            if shouldShowWelcomeScreen {
                // Applied once the welcome screen completes.
                pendingDeepLink = PendingDeepLink(tab: target, morePath: [], downloadsSection: section)
            } else {
                if let section { downloadsNavigator.show(section) }
                go(to: target)
            }
        default:
            return
        }
    }

    // MARK: - NZB deep links

    private var hasSABnzbdServer: Bool { !sabnzbdProfiles.isEmpty }

    /// Hands an incoming NZB straight to SABnzbd. There's no torrent-style staging
    /// sheet for Usenet deep links - SABnzbd's own defaults cover category and
    /// priority, so a confirm-and-send is the whole flow.
    private func send(_ link: NZBDeepLink) {
        guard !isSendingNZB else { return }
        isSendingNZB = true

        Task {
            defer { isSendingNZB = false }

            if !sabnzbdServiceManager.isConnected {
                await sabnzbdServiceManager.initialize(from: sabnzbdProfiles)
            }

            guard sabnzbdServiceManager.isConnected else {
                nzbStatusMessage = sabnzbdServiceManager.connectionError
                    ?? "Couldn't reach SABnzbd. Check the server in \(MoreDestination.sabnzbdSettings.userFacingPath)."
                return
            }

            do {
                switch link.payload {
                case .url(let url):
                    try await sabnzbdServiceManager.addURL(url)
                case .file(let data, let name):
                    try await sabnzbdServiceManager.addNZB(data: data, filename: name)
                }
                nzbStatusMessage = "Sent \(link.displayName) to SABnzbd."
                selectedTab = .downloads
            } catch {
                nzbStatusMessage = error.localizedDescription
            }
        }
    }


    #if os(macOS)
    private func isDefaultMagnetHandler() -> Bool {
        MagnetLinkHandler.isDefault
    }

    private func setAsDefaultMagnetHandler() {
        Task { @MainActor in
            try? await MagnetLinkHandler.setAsDefault()
        }
    }
    #endif

    private var activeServer: ServerProfile? {
        servers.first(where: { $0.isActive }) ?? servers.first
    }

    private var activeServerID: UUID? {
        activeServer?.id
    }

    private var sonarrProfile: ArrServiceProfile? {
        arrServiceManager.resolvedProfile(for: .sonarr, in: arrProfiles)
    }

    private var radarrProfile: ArrServiceProfile? {
        arrServiceManager.resolvedProfile(for: .radarr, in: arrProfiles)
    }

    private var prowlarrProfile: ArrServiceProfile? {
        arrServiceManager.resolvedProfile(for: .prowlarr, in: arrProfiles)
    }

    private var bazarrProfile: ArrServiceProfile? {
        arrServiceManager.resolvedProfile(for: .bazarr, in: arrProfiles)
    }

    private var seerrProfile: SeerrServiceProfile? {
        seerrProfiles.first(where: { $0.isEnabled }) ?? seerrProfiles.first
    }

    private var jellyfinProfile: JellyfinServiceProfile? {
        jellyfinProfiles.first(where: { $0.isEnabled }) ?? jellyfinProfiles.first
    }

    private var sabnzbdProfile: SABnzbdServiceProfile? {
        sabnzbdProfiles.first(where: { $0.isEnabled }) ?? sabnzbdProfiles.first
    }

    private var cleanuparrProfile: CleanuparrServiceProfile? {
        cleanuparrProfiles.first(where: { $0.isEnabled }) ?? cleanuparrProfiles.first
    }

    private var hasConfiguredAnyService: Bool {
        activeServer != nil || sabnzbdProfile != nil || sonarrProfile != nil || radarrProfile != nil || prowlarrProfile != nil || bazarrProfile != nil || seerrProfile != nil || jellyfinProfile != nil || cleanuparrProfile != nil
    }

    private var arrProfilesSyncKey: String {
        arrProfiles
            .map { "\($0.id.uuidString):\($0.serviceType):\($0.hostURL):\($0.isEnabled)" }
            .sorted()
            .joined(separator: "|")
    }

    private var seerrProfilesSyncKey: String {
        seerrProfiles
            .map { "\($0.id.uuidString):\($0.hostURL):\($0.isEnabled)" }
            .sorted()
            .joined(separator: "|")
    }

    private var jellyfinProfilesSyncKey: String {
        jellyfinProfiles
            .map { "\($0.id.uuidString):\($0.hostURL):\($0.isEnabled):\($0.authModeRaw)" }
            .sorted()
            .joined(separator: "|")
    }

    private var sabnzbdProfilesSyncKey: String {
        sabnzbdProfiles
            .map { "\($0.id.uuidString):\($0.hostURL):\($0.isEnabled)" }
            .sorted()
            .joined(separator: "|")
    }

    private var cleanuparrProfilesSyncKey: String {
        cleanuparrProfiles
            .map { "\($0.id.uuidString):\($0.hostURL):\($0.isEnabled)" }
            .sorted()
            .joined(separator: "|")
    }

    private var connectionRetryLoopKey: String {
        [
            scenePhase == .active ? "active" : "paused",
            shouldShowWelcomeScreen ? "welcome" : "content",
            activeServerID?.uuidString ?? "no-qbittorrent",
            arrProfilesSyncKey,
            seerrProfilesSyncKey,
            jellyfinProfilesSyncKey,
            sabnzbdProfilesSyncKey,
            cleanuparrProfilesSyncKey
        ].joined(separator: "|")
    }

    private var shouldShowWelcomeScreen: Bool {
        didEvaluateWelcomeState ? isInWelcomeFlow : !hasConfiguredAnyService
    }

    private func evaluateInitialWelcomeStateIfNeeded() {
        guard !didEvaluateWelcomeState else { return }

        isInWelcomeFlow = !hasConfiguredAnyService
        didEvaluateWelcomeState = true
    }

    private func initializeServices() {
        servicesTask?.cancel()

        guard let server = activeServer else {
            appServices?.syncService.stopPolling()
            withAnimation(.snappy) {
                appServices = nil
                connectionError = nil
                isConnecting = false
            }
            return
        }

        let previousServices = appServices
        withAnimation(.snappy) {
            isConnecting = true
            connectionError = nil
        }

        servicesTask = Task {
            do {
                let username = try await KeychainHelper.shared.read(key: server.usernameKey) ?? ""
                let password = try await KeychainHelper.shared.read(key: server.passwordKey) ?? ""

                guard !username.isEmpty, !password.isEmpty else {
                    guard !Task.isCancelled else { return }
                    previousServices?.syncService.stopPolling()
                    withAnimation(.snappy) {
                        appServices = nil
                        connectionError = "Credentials not found. Please re-enter your server details."
                        isConnecting = false
                    }
                    return
                }

                let services = try await AppServices.build(from: server, username: username, password: password)
                guard !Task.isCancelled else {
                    services.syncService.stopPolling()
                    return
                }
                previousServices?.syncService.stopPolling()
                await services.syncService.refreshNow()
                guard !Task.isCancelled else {
                    services.syncService.stopPolling()
                    return
                }
                services.syncService.startPolling()

                // Update last connected
                server.lastConnected = .now
                do {
                    try modelContext.save()
                } catch {
                    InAppNotificationCenter.shared.showError(
                        title: "Couldn't Save Server State",
                        message: error.localizedDescription
                    )
                }

                guard !Task.isCancelled else {
                    services.syncService.stopPolling()
                    return
                }
                withAnimation(.snappy) {
                    appServices = services
                    isConnecting = false
                }

                #if os(macOS)
                if !hasPromptedForMagnetHandler && !isDefaultMagnetHandler() {
                    hasPromptedForMagnetHandler = true
                    showMagnetHandlerPrompt = true
                }
                #endif

                if let pending = pendingMagnetURL {
                    magnetDeepLink = MagnetDeepLink(url: pending)
                    pendingMagnetURL = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                previousServices?.syncService.stopPolling()
                withAnimation(.snappy) {
                    appServices = nil
                    connectionError = error.localizedDescription
                    isConnecting = false
                }
                // A magnet opened at cold launch stays queued in pendingMagnetURL and is
                // presented once a retry reconnects - let the user know it wasn't lost.
                if pendingMagnetURL != nil {
                    InAppNotificationCenter.shared.showSuccess(
                        title: "Magnet Queued",
                        message: "It will be added once Trawl reconnects to your server."
                    )
                }
            }
        }
    }

    private func retryDisconnectedConnections() async {
        guard !shouldShowWelcomeScreen else { return }

        if activeServer != nil && appServices == nil && !isConnecting {
            initializeServices()
        }

        if !seerrProfiles.isEmpty && !seerrServiceManager.isConnected && !seerrServiceManager.isConnecting {
            await seerrServiceManager.initialize(from: seerrProfiles)
        }

        if !jellyfinProfiles.isEmpty && !jellyfinServiceManager.isConnected && !jellyfinServiceManager.isConnecting {
            await jellyfinServiceManager.initialize(from: jellyfinProfiles)
        }

        // `didRejectCredentials` and not merely `!isConnected`: a 401 clears the
        // connection, which re-keys this retry loop and lands straight back here,
        // so the app reconnected to the server that had just rejected its key. A
        // wrong key does not fix itself on a timer; the user has been told to
        // update it in Settings, and saving there connects directly.
        if !sabnzbdProfiles.isEmpty && !sabnzbdServiceManager.isConnected
            && !sabnzbdServiceManager.isConnecting && !sabnzbdServiceManager.didRejectCredentials {
            await sabnzbdServiceManager.initialize(from: sabnzbdProfiles)
        }

        if !cleanuparrProfiles.isEmpty && !cleanuparrServiceManager.isConnected && !cleanuparrServiceManager.isConnecting {
            await cleanuparrServiceManager.initialize(from: cleanuparrProfiles)
        }

        await arrServiceManager.retryDisconnected()
    }

    private func refreshArrConfiguration() {
        Task {
            await arrServiceManager.refreshConfiguration()
        }
    }
}

#if DEBUG
extension ContentView {
    init(
        previewSelectedTab: RootTab,
        previewMorePath: [MoreDestination] = [],
        previewAppServices: AppServices? = AppServices.disconnected(),
        previewIsConnecting: Bool = false,
        previewConnectionError: String? = nil,
        previewIsInWelcomeFlow: Bool = false
    ) {
        self._appServices = State(initialValue: previewAppServices)
        self._connectionError = State(initialValue: previewConnectionError)
        self._isConnecting = State(initialValue: previewIsConnecting)
        self._isInWelcomeFlow = State(initialValue: previewIsInWelcomeFlow)
        self._selectedTab = State(initialValue: previewSelectedTab)
        self._morePath = State(initialValue: previewMorePath)
        self._didEvaluateWelcomeState = State(initialValue: true)
        self._hasSetStartupTab = State(initialValue: true)
        self.isPreview = true
    }
}

#Preview("Content - More Tab") {
    PreviewHost(
        profiles: .allServices,
        arr: .preview(.allConfigured),
        appServices: AppServices.disconnected(),
        notificationCenter: InAppNotificationCenter(
            previewNotifications: [
                NotificationLogEntry(
                    title: "Download Complete",
                    message: "A Radarr movie finished importing.",
                    style: .success,
                    source: .inApp,
                    timestamp: Date().addingTimeInterval(-600)
                )
            ],
            lastReadDate: Date().addingTimeInterval(-3_600)
        )
    ) {
        ContentView(
            previewSelectedTab: .more,
            previewAppServices: AppServices.disconnected()
        )
    }
}

#Preview("Content - Welcome") {
    PreviewHost(
        profiles: .empty,
        arr: .preview(.noneConfigured),
        jellyfin: .preview(.notConfigured),
        seerr: .preview(.notConfigured),
        appServices: nil,
        notificationCenter: InAppNotificationCenter(previewNotifications: [])
    ) {
        ContentView(
            previewSelectedTab: .downloads,
            previewAppServices: nil,
            previewIsInWelcomeFlow: true
        )
    }
}

#Preview("Duo Inner - Three Column", traits: .fixedLayout(width: 951, height: 669)) {
    PreviewHost(
        profiles: .allServices,
        arr: .preview(.allConfigured),
        appServices: AppServices.disconnected(),
        notificationCenter: InAppNotificationCenter(previewNotifications: [])
    ) {
        ContentView(
            previewSelectedTab: .downloads,
            previewAppServices: AppServices.disconnected()
        )
    }
    .environment(\.horizontalSizeClass, .regular)
    .environment(\.verticalSizeClass, .regular)
}

#Preview("Duo Outer - Landscape", traits: .fixedLayout(width: 678, height: 466)) {
    PreviewHost(
        profiles: .allServices,
        arr: .preview(.allConfigured),
        appServices: AppServices.disconnected(),
        notificationCenter: InAppNotificationCenter(previewNotifications: [])
    ) {
        ContentView(
            previewSelectedTab: .downloads,
            previewAppServices: AppServices.disconnected()
        )
    }
    .environment(\.horizontalSizeClass, .compact)
    .environment(\.verticalSizeClass, .compact)
}
#endif

private struct MagnetDeepLink: Identifiable {
    let id = UUID()
    let url: String
}

/// An NZB arriving from outside the app. There is no `nzb:` URL scheme worth
/// registering - nothing on iOS emits one - so the two shapes that actually
/// reach us are a `file:` URL (Files / Safari downloads / "Open in Trawl", via
/// the NZB document type declared in `TrawlApp-Info.plist`) and an http(s) link
/// whose path ends in `.nzb`. `trawl://add-nzb?url=…` is accepted too, for
/// Shortcuts.
private struct NZBDeepLink {
    enum Payload {
        case url(URL)
        case file(data: Data, name: String)
    }

    let payload: Payload
    let displayName: String

    init?(openedURL url: URL) {
        if url.isFileURL {
            guard Self.isNZBFileName(url.lastPathComponent) else { return nil }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            self.payload = .file(data: data, name: url.lastPathComponent)
            self.displayName = url.lastPathComponent
            return
        }

        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        guard Self.isNZBFileName(url.lastPathComponent) else { return nil }
        self.payload = .url(url)
        self.displayName = url.lastPathComponent
    }

    init?(trawlURL url: URL) {
        guard url.scheme?.lowercased() == "trawl", url.host?.lowercased() == "add-nzb" else {
            return nil
        }
        guard
            let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name.lowercased() == "url" })?
                .value,
            let target = URL(string: raw)
        else { return nil }

        self.payload = .url(target)
        self.displayName = target.lastPathComponent.isEmpty ? raw : target.lastPathComponent
    }

    /// Mirrors `AddTorrentSheet.isNZBFileName` - SABnzbd also serves gzipped NZBs.
    private static func isNZBFileName(_ fileName: String) -> Bool {
        let lowercased = fileName.lowercased()
        return lowercased.hasSuffix(".nzb") || lowercased.hasSuffix(".nzb.gz")
    }
}

extension ContentView {
    /// `trawl://downloads/issues` or `trawl://downloads?section=issues` - both
    /// forms resolve to a `DownloadSection`. Absent or unknown means "leave the
    /// segment alone".
    fileprivate static func downloadsSection(from url: URL) -> DownloadSection? {
        let pathSegment = url.path
            .split(separator: "/")
            .first
            .map(String.init)
        let querySegment = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name.lowercased() == "section" }?
            .value
        guard let raw = pathSegment ?? querySegment else { return nil }
        return DownloadSection.allCases.first { $0.rawValue.lowercased() == raw.lowercased() }
    }
}

private struct PendingDeepLink {
    let tab: RootTab
    let morePath: [MoreDestination]
    /// Only meaningful for `.downloads`; steers the segment bar once the tab is up.
    var downloadsSection: DownloadSection?
}

private extension View {
    /// On iOS 27 selecting a `.search` tab no longer turns the tab bar into a
    /// search field at the bottom of the screen, as it did on iOS 26: the
    /// screen's own field shows at the top under its title instead. Linking
    /// search activation to the tab's selection brings the bottom field back,
    /// with the keyboard up. Its close button would return to the previous tab;
    /// `searchTabCloseStaysOnSearch()` on the tab's content keeps it on Search.
    /// iOS 26 keeps its default, which already shows the bottom field.
    @ViewBuilder
    func searchTabActivatesSearch() -> some View {
        #if os(iOS)
        if #available(iOS 27.0, *) {
            tabViewSearchActivation(.searchTabSelection)
        } else {
            self
        }
        #else
        self
        #endif
    }
}
