import SwiftUI

/// One group of sidebar rows.
///
/// The sections replace the seven hub *screens* the sidebar used to list. A hub was
/// a screen whose entire job was to show you a list of the screens underneath it -
/// which is what a sidebar already is, so on a display wide enough to hold one the
/// hub was a click spent on nothing. Integrations & Automation is now a heading, not
/// a destination, and the four screens it used to introduce are rows in their own
/// right.
///
/// Collapsible, and the collapse is remembered: thirty rows is a lot to re-collapse
/// on every launch, and a section someone has closed is a statement about what they
/// use rather than a transient bit of view state.
enum SidebarSection: String, CaseIterable, Identifiable, Codable {
    case library = "Library"
    case requests = "Requests & Access"
    case mediaServer = "Media Server"
    case integrations = "Integrations"
    case management = "Management"
    case system = "System"

    var id: String { rawValue }

    var title: String { rawValue }

    /// The rows, in the order they appear.
    var rows: [RootTab] {
        switch self {
        case .library:
            [.downloads, .series, .movies, .missing, .blocklist, .calendar, .search]
        case .requests:
            [.requests, .issues, .users]
        case .mediaServer:
            [.jellyfinLibraries, .jellyfinSessions, .jellyfinPlugins]
        case .integrations:
            [.indexers, .downloadClients, .newsServers, .linkedApplications, .remotePaths, .cleanuparr]
        case .management:
            [.downloadOrganization, .rootFolders, .qualityProfiles, .qualityDefinitions, .naming, .libraryImport, .manualImport, .subtitles]
        case .system:
            // Settings sits at the bottom of System rather than in a section of its
            // own: it is one row, and a heading over a single row is a heading that
            // says nothing. On macOS it is also in the menu bar, where a Mac user
            // looks for it first.
            [.setupCheck, .health, .tasks, .logs, .diskSpace, .updates, .backups, .settings]
        }
    }
}

enum RootTab: Hashable, CaseIterable {
    /// iPhone only: Series and Movies together, switched by the title menu. The
    /// sidebar has a row for each instead. See `LibraryTabView`.
    case library
    case downloads
    case series
    case movies
    case search
    case more

    // MARK: - Sidebar-only destinations
    //
    // On iPhone these live *inside* More, reached through its list and the hub
    // screens under it. On iPad and Mac there is no More: each screen worth going to
    // is a sidebar row of its own, so what is three taps away on a phone is one click
    // away on a display with room to show the map.
    //
    // They are still `RootTab` cases rather than a second enum because `TabView`
    // takes one selection type for every tab it holds. The two groups are told apart
    // by `isSidebarOnly`, which drives the `defaultVisibility` calls in `ContentView`
    // and keeps these out of places that mean "primary tab", such as the startup-tab
    // picker in Settings.

    case blocklist
    case missing
    case calendar

    case requests
    case issues
    case users

    case jellyfinLibraries
    case jellyfinSessions
    case jellyfinTranscoding
    case jellyfinPlugins
    case jellyfinActivity

    case indexers
    case downloadClients
    case newsServers
    case linkedApplications
    case remotePaths
    case cleanuparr

    case rootFolders
    case downloadOrganization
    case qualityProfiles
    case qualityDefinitions
    case naming
    case libraryImport
    case manualImport
    case subtitles

    case setupCheck
    case health
    case tasks
    case logs
    case diskSpace
    case updates
    case backups
    case settings

    var displayName: String {
        switch self {
        case .library: "Library"
        case .downloads: "Downloads"
        case .blocklist: "Blocklist"
        case .series: "Series"
        case .movies: "Movies"
        case .search: "Search"
        case .more: "More"
        case .missing: "Missing"
        case .calendar: "Calendar"
        case .requests: "Requests"
        case .issues: "Issues"
        case .users: "Users"
        case .jellyfinLibraries: "Libraries"
        case .jellyfinSessions: "Sessions"
        case .jellyfinTranscoding: "Transcoding"
        case .jellyfinPlugins: "Plugins"
        case .jellyfinActivity: "Activity"
        case .indexers: "Indexers"
        case .downloadClients: "Download Clients"
        case .newsServers: "News Servers"
        case .linkedApplications: "Linked Applications"
        case .remotePaths: "Remote Path Mappings"
        case .cleanuparr: "Cleanuparr"
        case .rootFolders: "Root Folders"
        case .downloadOrganization: "Categories, Tags & Scripts"
        case .qualityProfiles: "Quality Profiles"
        case .qualityDefinitions: "Quality Definitions"
        case .naming: "Naming"
        case .libraryImport: "Library Import"
        case .manualImport: "Manual Import"
        case .subtitles: "Subtitles"
        case .setupCheck: "Setup Check"
        case .health: "Health"
        case .tasks: "Tasks"
        case .logs: "Logs & Activity"
        case .diskSpace: "Disk Space"
        case .updates: "Updates"
        case .backups: "Backups"
        case .settings: "Settings"
        }
    }

    /// True for the destinations that appear only in the sidebar, never in the tab
    /// bar. The tab bar keeps More instead, so collapsing back to a tab bar - which a
    /// narrow multitasking slot does at any moment - still reaches every one of these
    /// through the list they came from. Neither chrome has a dead end.
    var isSidebarOnly: Bool {
        !Self.compactTabs.contains(self)
    }

    /// The iPhone tab bar, in order.
    ///
    /// Library first because most jobs start from a title. Downloads is not here:
    /// it lives in the bar above the tabs, which shows what is downloading on every
    /// screen and opens the full list with a tap. Series and Movies are one tab,
    /// and the slot that freed went to Calendar.
    static let compactTabs: [RootTab] = [.library, .calendar, .more, .search]


    /// Which screen this destination roots its stack at. `nil` for the primary tabs,
    /// which have views of their own.
    var moreRoot: MoreDestination? {
        switch self {
        case .library, .downloads, .blocklist, .series, .movies, .search, .more: nil
        case .missing: .wanted
        case .calendar: .calendar
        case .requests: .seerrAdmin
        case .issues: .seerrIssues
        case .users: .unifiedUsers
        case .jellyfinLibraries: .jellyfinLibraries
        case .jellyfinSessions: .jellyfinSessions
        case .jellyfinTranscoding: .jellyfinTranscoding
        case .jellyfinPlugins: .jellyfinPlugins
        case .jellyfinActivity: .jellyfinActivityLog
        case .indexers: .prowlarrIndexers
        case .downloadClients: .downloadClientsManagement
        case .newsServers: .newsServers
        case .linkedApplications: .linkedApplicationsManagement
        case .remotePaths: .remotePathMappings
        case .cleanuparr: .cleanuparrDashboard
        case .rootFolders: .rootFolders
        case .downloadOrganization: .downloadOrganization
        case .qualityProfiles: .qualityProfiles
        case .qualityDefinitions: .qualityDefinitions
        case .naming: .arrNaming
        case .libraryImport: .libraryImport
        case .manualImport: .manualImport
        case .subtitles: .subtitleManagement
        case .setupCheck: .setupCheck
        case .health: .health
        case .tasks: .tasksHub
        case .logs: .logsAndEvents
        case .diskSpace: .diskSpace
        case .updates: .updatesHub
        case .backups: .backupsHub
        case .settings: .settings
        }
    }

    /// Where a sidebar search result should land.
    ///
    /// Matched on the destination first, because most index entries now *are* a
    /// sidebar row and selecting it is both the shortest route and the one with an
    /// obvious way back. Only a leaf that has no row of its own - such as a
    /// per-service settings screen - falls through to its section's
    /// first row and is shown in its detail column.
    static func owningSidebarDestination(
        for destination: MoreDestination?,
        category: String
    ) -> RootTab {
        if let destination, let exact = allCases.first(where: { $0.moreRoot == destination }) {
            return exact
        }
        // Downloads' own sub-routes ("Downloads › Client Management") belong to the
        // Downloads tab, hence the prefix match rather than equality.
        if category.hasPrefix("Downloads") { return .downloads }

        return switch category {
        case "Monitoring": .missing
        case "Series & Movies": .calendar
        case "Library Management": .rootFolders
        case "Requests & Access": .requests
        case "Media Server": .jellyfinLibraries
        case "Integrations & Automation": .indexers
        case "Tasks": .tasks
        case "System": .setupCheck
        case "Logs": .logs
        case "Settings": .settings
        // Anything new in the index lands in Settings rather than nowhere. A wrong
        // row is recoverable; a result that does nothing when clicked is not.
        default: .settings
        }
    }

    /// A stable identifier for this destination's sidebar row.
    ///
    /// Exists so a UI test can select a destination without matching on its label.
    /// Labels collide: the Downloads row's badge makes its label "Downloads, 2", and
    /// a prefix match written to allow for that also matches the Downloads tab's own
    /// "Downloads, change view" title menu - which a capture run duly tapped, opening
    /// a popover that swallowed every tap after it.
    var navigationIdentifier: String { "nav.\(self)" }

    var systemImage: String {
        switch self {
        case .library: "rectangle.stack"
        case .downloads: "tray.and.arrow.down"
        case .blocklist: "hand.raised.slash"
        case .series: ServiceIdentity.sonarr.tabSystemImage
        case .movies: ServiceIdentity.radarr.tabSystemImage
        case .search: "magnifyingglass"
        case .more: "ellipsis"
        case .missing: "exclamationmark.magnifyingglass"
        case .calendar: "calendar"
        case .requests: "square.and.arrow.down.on.square"
        case .issues: "exclamationmark.bubble"
        case .users: "person.2"
        case .jellyfinLibraries: "books.vertical"
        case .jellyfinSessions: "play.rectangle.on.rectangle"
        case .jellyfinTranscoding: "wand.and.rays"
        case .jellyfinPlugins: "puzzlepiece.extension"
        case .jellyfinActivity: "list.bullet.rectangle"
        case .indexers: "magnifyingglass.circle"
        case .downloadClients: "arrow.down.circle"
        case .newsServers: "server.rack"
        case .linkedApplications: "link"
        case .remotePaths: "arrow.triangle.branch"
        case .cleanuparr: "sparkles"
        case .rootFolders: "folder"
        case .downloadOrganization: "tag"
        case .qualityProfiles: "slider.horizontal.3"
        case .qualityDefinitions: "chart.bar"
        case .naming: "character.cursor.ibeam"
        case .libraryImport: "square.and.arrow.down.on.square"
        case .manualImport: "tray.and.arrow.down"
        case .subtitles: "captions.bubble"
        case .setupCheck: "checklist"
        case .health: "stethoscope"
        case .tasks: "clock.arrow.2.circlepath"
        case .logs: "doc.text.magnifyingglass"
        case .diskSpace: "internaldrive"
        case .updates: "arrow.triangle.2.circlepath"
        case .backups: "externaldrive.badge.timemachine"
        case .settings: "gearshape"
        }
    }

    /// The tabs offered as a launch destination. Deliberately not `allCases`: the
    /// sidebar-only destinations do not exist on iPhone, where this setting is read,
    /// and offering thirty options for a preference that means "which of the main
    /// tabs opens first" would make the choice harder rather than richer.
    static var startupChoices: [RootTab] {
        compactTabs.filter { $0 != .search }
    }

    /// The startup tab when none has been chosen. Launch and Settings both read it:
    /// Settings once defaulted to Downloads while launch defaulted to Library, so a
    /// fresh install opened on Library and showed a picker with nothing selected.
    static let defaultStartupTab: RootTab = .library

    /// Whether Settings offers the Startup Tab choice. Hidden for now. While it is,
    /// launch ignores a stored choice as well: one made before the setting was hidden
    /// could no longer be changed. The resolvers below stay for when it comes back.
    static let offersStartupTabChoice = false

    /// The stored startup tab launch honours: the stored one while the choice is
    /// offered, otherwise the default.
    static func launchStartup(stored: String) -> String {
        offersStartupTabChoice ? stored : defaultStartupTab.displayName
    }

    /// The tab a stored startup tab names. Stored as a display name, from when the
    /// setting offered the old tab bar; "Torrents" is Downloads' old name, and
    /// anything unknown is the default.
    static func storedStartupTab(_ stored: String) -> RootTab {
        let name = stored == "Torrents" ? RootTab.downloads.displayName : stored
        return allCases.first { $0.displayName == name } ?? defaultStartupTab
    }

    /// The tab-bar tab a stored startup tab opens, and the library scope to show.
    ///
    /// Always one of `startupChoices`, so the Settings picker can show the tab the
    /// app really opens on: Series and Movies are Library with that scope, and
    /// Downloads, which is not a tab, is the default.
    static func compactStartup(stored: String) -> (tab: RootTab, scope: LibraryScope?) {
        if let mapped = compactTab(for: storedStartupTab(stored)), startupChoices.contains(mapped.tab) {
            return mapped
        }
        return (defaultStartupTab, nil)
    }

    /// What a stored startup tab, or a tab another part of the app asks for, means
    /// on the iPhone tab bar - which has no Series, Movies or Downloads tab.
    ///
    /// `nil` means "not a tab here": Downloads opens the notification sheet on its
    /// Downloads section instead, and a sidebar-only destination is pushed inside
    /// More. The library kinds come back with the scope to show.
    static func compactTab(for tab: RootTab) -> (tab: RootTab, scope: LibraryScope?)? {
        switch tab {
        case .series: (.library, .series)
        case .movies: (.library, .movies)
        case .library, .calendar, .more, .search: (tab, nil)
        default: nil
        }
    }

    /// The sidebar's equivalent of a compact-only tab. The sidebar has no Library
    /// row, so Library opens Series there, which is where the tab bar's old first
    /// library tab pointed.
    ///
    /// It has no More row either - every hub More holds is a sidebar row of its own -
    /// so More opens Series too. Before this, a startup tab of More on an unfolded
    /// iPhone Duo selected a destination the sidebar does not list and showed the
    /// phone's More screen beside it.
    var sidebarDestination: RootTab {
        switch self {
        case .library, .more: .series
        default: self
        }
    }

    /// The sidebar row for a screen More pushes as its first level, if there is one.
    static func sidebarDestination(forMoreRoot root: MoreDestination) -> RootTab? {
        // Blocklist is a sidebar row without a `moreRoot`: the sidebar shows it as a
        // column, More pushes it.
        root == .blocklist ? .blocklist : sidebarDestinations.first { $0.moreRoot == root }
    }

    /// Every sidebar row, in section order.
    static var sidebarDestinations: [RootTab] {
        SidebarSection.allCases.flatMap(\.rows)
    }
}

extension EnvironmentValues {
    /// Whether the chrome around this screen is the tab bar.
    ///
    /// Set by `ContentView.compactTabs` and by nothing else, so it is false in the
    /// iPad sidebar and in every Mac window. Screens ask this rather than reading
    /// `horizontalSizeClass`, because inside a `NavigationSplitView` the size class
    /// describes the *column* - a sidebar or content column is narrow, and reports
    /// compact, in a window that is showing no tab bar at all.
    @Entry var hasTabBarChrome: Bool = false
}
