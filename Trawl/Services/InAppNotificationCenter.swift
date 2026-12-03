import CoreGraphics
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

@MainActor
@Observable
final class InAppNotificationCenter {
    static let shared = InAppNotificationCenter()

    private static let persistenceKey = "InAppNotificationCenter.recentNotifications"
    private static let lastReadKey = "InAppNotificationCenter.lastReadDate"

    private(set) var currentBanner: InAppBannerItem?
    private(set) var recentNotifications: [NotificationLogEntry] = InAppNotificationCenter.loadPersistedNotifications()
    private(set) var lastReadDate: Date = InAppNotificationCenter.loadLastReadDate()
    private(set) var activeImportJobs: [ActiveImportJob] = []
    var runningQuickActionIDs: Set<String> = []
    var isPresentingRecentNotifications = false
    /// Whether the panel was opened on the sheet chrome (folded / compact) or the
    /// popover one, recorded by the root when the flag goes up. A Duo folding with
    /// the popover open changes the chrome before the root can lower the flag, and
    /// for that moment the sheet read the popover's flag as its own: SwiftUI tried
    /// to present it over the still-closing popover, UIKit refused, and the sheet
    /// never presented again however often the flag was raised.
    var recentNotificationsOpenedAsSheet: Bool?

    /// Whether the panel is up on the given chrome. Each presentation answers only
    /// for the chrome it was opened on.
    func isPresentingRecentNotifications(asSheet: Bool) -> Bool {
        isPresentingRecentNotifications && recentNotificationsOpenedAsSheet == asSheet
    }
    var currentBannerHasAction: Bool { currentBanner?.action != nil }
    var unreadCount: Int { recentNotifications.filter { $0.timestamp > lastReadDate }.count }
    var runningImportJobsCount: Int { activeImportJobs.filter { $0.status == .running }.count }
    var hasRunningImportJobs: Bool { activeImportJobs.contains { $0.status == .running } }

    // Current banner frame in window coordinates. Used by the iOS passthrough
    // window's hit test so touches inside the banner reach SwiftUI's gesture
    // system. ObservationIgnored - read imperatively from UIKit, not via views.
    @ObservationIgnored var bannerFrame: CGRect = .zero

    private var queuedBanners: [InAppBannerItem] = []
    private var dismissTask: Task<Void, Never>?

    /// How close together banners have to arrive to be collapsed into one.
    ///
    /// Long enough to catch a burst - ten movies finishing an import land over a few
    /// seconds, not instantly - and short enough that two genuinely separate events
    /// still read as two. The window is measured from the *first* banner in a run, so
    /// a steady trickle eventually starts a new summary rather than incrementing one
    /// count forever.
    private static let coalescingWindow: TimeInterval = 6

    /// When the run currently on screen (or queued) started, per group.
    private var coalescingRunStart: [String: Date] = [:]

    #if os(iOS)
    private let notificationGenerator = UINotificationFeedbackGenerator()
    private let impactGenerator = UIImpactFeedbackGenerator(style: .medium)

    private var hapticsEnabled: Bool {
        UserDefaults.standard.object(forKey: "hapticsEnabled") as? Bool ?? true
    }
    #endif

    func showDownloadCompleted(name: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        showSuccess(title: "Download Complete", message: trimmedName, isOutcome: true)
    }

    func showProgress(title: String, message: String, key: String? = nil, source: NotificationLogEntry.Source = .inApp) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedMessage.isEmpty else { return }
        if NotificationLogPolicy.logs(style: .progress, source: source, destination: nil, isOutcome: false) {
            appendLog(title: trimmedTitle, message: trimmedMessage, style: .progress, source: source)
        }

        presentImmediately(
            InAppBannerItem(
                title: trimmedTitle,
                message: trimmedMessage,
                systemImage: "arrow.triangle.2.circlepath",
                style: .progress,
                action: nil,
                key: key,
                showsProgressView: true,
                automaticallyDismisses: false
            ),
            requeueCurrent: true
        )
    }

    func showSuccess(
        title: String,
        message: String,
        action: InAppBannerAction? = nil,
        source: NotificationLogEntry.Source = .inApp,
        destination: NotificationLogDestination? = nil,
        isOutcome: Bool = false
    ) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedMessage.isEmpty else { return }
        if NotificationLogPolicy.logs(style: .success, source: source, destination: destination, isOutcome: isOutcome) {
            appendLog(
                title: trimmedTitle,
                message: trimmedMessage,
                style: .success,
                source: source,
                destination: destination
            )
        }

        #if os(iOS)
        if hapticsEnabled { notificationGenerator.notificationOccurred(.success) }
        #endif

        enqueue(InAppBannerItem(
            title: trimmedTitle,
            message: trimmedMessage,
            systemImage: "checkmark.circle.fill",
            style: .success,
            action: action,
            key: nil,
            showsProgressView: false,
            automaticallyDismisses: true
        ))
    }

    func replaceProgressWithSuccess(
        key: String,
        title: String,
        message: String,
        action: InAppBannerAction? = nil,
        destination: NotificationLogDestination? = nil
    ) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedMessage.isEmpty else { return }

        // Record in recent notifications and update unread count
        appendLog(
            title: trimmedTitle,
            message: trimmedMessage,
            style: .success,
            source: .inApp,
            destination: destination
        )

        removeQueuedBanner(matching: key)
        if currentBanner?.key == key {
            #if os(iOS)
                if hapticsEnabled { notificationGenerator.notificationOccurred(.success) }
            #endif
            presentImmediately(makeBanner(title: trimmedTitle, message: trimmedMessage, style: .success, action: action), requeueCurrent: false)
            return
        }
        // Use updated trimmed values
        #if os(iOS)
        if hapticsEnabled { notificationGenerator.notificationOccurred(.success) }
        #endif

        enqueue(InAppBannerItem(
            title: trimmedTitle,
            message: trimmedMessage,
            systemImage: "checkmark.circle.fill",
            style: .success,
            action: action,
            key: nil,
            showsProgressView: false,
            automaticallyDismisses: true
        ))
    }

    /// Records a notification in the Recent Notifications log without presenting
    /// a banner or firing haptics. For confirmations whose feedback is already
    /// visible elsewhere (in-view status cards, webhook pushes) - the event stays
    /// auditable in the log without stacking a redundant banner.
    func logSilently(
        title: String,
        message: String,
        style: InAppBannerStyle = .success,
        source: NotificationLogEntry.Source = .inApp
    ) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedMessage.isEmpty else { return }
        appendLog(title: trimmedTitle, message: trimmedMessage, style: style, source: source)
    }

    func showError(title: String, message: String, source: NotificationLogEntry.Source = .inApp) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedMessage.isEmpty else { return }
        appendLog(title: trimmedTitle, message: trimmedMessage, style: .error, source: source)

        #if os(iOS)
        if hapticsEnabled { notificationGenerator.notificationOccurred(.error) }
        #endif

        enqueue(InAppBannerItem(
            title: trimmedTitle,
            message: trimmedMessage,
            systemImage: "exclamationmark.triangle.fill",
            style: .error,
            action: nil,
            key: nil,
            showsProgressView: false,
            automaticallyDismisses: true
        ))
    }

    func replaceProgressWithError(key: String, title: String, message: String) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedMessage.isEmpty else { return }

        // Record in recent notifications and update unread count
        appendLog(title: trimmedTitle, message: trimmedMessage, style: .error, source: .inApp)

        removeQueuedBanner(matching: key)
        if currentBanner?.key == key {
            #if os(iOS)
                if hapticsEnabled { notificationGenerator.notificationOccurred(.error) }
            #endif
            presentImmediately(makeBanner(title: trimmedTitle, message: trimmedMessage, style: .error, action: nil), requeueCurrent: false)
            return
        }
        // Use updated trimmed values
        #if os(iOS)
        if hapticsEnabled { notificationGenerator.notificationOccurred(.error) }
        #endif

        enqueue(InAppBannerItem(
            title: trimmedTitle,
            message: trimmedMessage,
            systemImage: "exclamationmark.triangle.fill",
            style: .error,
            action: nil,
            key: nil,
            showsProgressView: false,
            automaticallyDismisses: true
        ))
    }

    func clearRecentNotifications() {
        recentNotifications.removeAll()
        persistNotifications()
    }

    func removeNotification(id: UUID) {
        recentNotifications.removeAll { $0.id == id }
        persistNotifications()
    }

    func markAllRead() {
        lastReadDate = Date()
        UserDefaults.standard.set(lastReadDate.timeIntervalSince1970, forKey: Self.lastReadKey)
    }

    func dismissBanner(matching key: String) {
        removeQueuedBanner(matching: key)
        guard currentBanner?.key == key else { return }
        dismissCurrentBanner()
    }

    func triggerImpact() {
        #if os(iOS)
        if hapticsEnabled { impactGenerator.impactOccurred() }
        #endif
    }

    func reportFailure(_ action: String, error: Error) {
        showError(title: "\(action) Failed", message: error.localizedDescription)
    }

    func reportFailure(_ action: String, message: String) {
        showError(title: "\(action) Failed", message: message)
    }

    func showMonitoringChanged(itemName: String, itemType: String, isMonitoring: Bool) {
        let trimmedName = itemName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedType = itemType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedType.isEmpty else { return }

        if isMonitoring {
            showSuccess(title: "Monitoring Enabled", message: "\(trimmedName) added to \(trimmedType.lowercased()) monitoring.")
        } else {
            showSuccess(title: "Monitoring Disabled", message: "\(trimmedName) removed from \(trimmedType.lowercased()) monitoring.")
        }
    }

    func dismissCurrentBanner() {
        dismissTask?.cancel()
        dismissTask = nil
        currentBanner = nil

        // Brief delay before showing next banner to allow for dismissal animation
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self.showNext()
        }
    }

    func fireCurrentBannerAction() {
        let action = currentBanner?.action
        dismissCurrentBanner()
        action?.handler()
    }

    func showRecentNotifications() {
        isPresentingRecentNotifications = true
    }

    /// The tab the sheet should open on, or switch to if it is already open. Read and
    /// cleared by the sheet. `nil` keeps whichever tab the user last had open.
    var requestedSheetTab: NotificationSheetTab?
    /// The tab the sheet was last left on, for this launch only. A fresh launch
    /// opens on Alerts; a tab remembered from last week answers a different question.
    var lastSheetTab: NotificationSheetTab?

    /// Opens the notification sheet on Downloads - the iPhone's home for downloads,
    /// now that they have no tab of their own.
    func showDownloads() {
        showRecentNotifications(on: .downloads)
    }

    /// Opens the sheet on a given tab: the one holding whatever the bar was showing.
    func showRecentNotifications(on tab: NotificationSheetTab?) {
        requestedSheetTab = tab
        isPresentingRecentNotifications = true
    }

    // MARK: - Quick action runs

    /// When each quick action last finished, for the "Last run" line on Actions.
    /// Kept per launch: it answers "did I already do this just now?", and a stale
    /// time from last week would answer a different question.
    private(set) var lastQuickActionRuns: [String: QuickActionRunRecord] = [:]

    func recordQuickActionRun(_ actionID: String, succeeded: Bool, targetCount: Int, at date: Date = .now) {
        lastQuickActionRuns[actionID] = QuickActionRunRecord(date: date, succeeded: succeeded, targetCount: targetCount)
    }

    /// What tapping a banner does, wherever it is presented.
    ///
    /// The Dynamic Island toast and the legacy top banner both route their tap
    /// here so the two presentations cannot drift apart: a banner carrying an
    /// action performs it, and a banner without one opens the notification
    /// history. Tapping when nothing is showing does nothing.
    func activateCurrentBanner() {
        guard currentBanner != nil else { return }

        if currentBannerHasAction {
            fireCurrentBannerAction()
        } else {
            showRecentNotifications()
            dismissCurrentBanner()
        }
    }

    // MARK: - Active Import Jobs

    /// Register a live import job for visibility in the notifications sheet.
    /// Returns an opaque ID the caller uses to mark completion.
    @discardableResult
    func startImportJob(
        serviceTitle: String,
        serviceSystemImage: String,
        serviceTint: ImportJobTint,
        folderName: String,
        primaryName: String,
        fileCount: Int,
        fileNames: [String] = []
    ) -> UUID {
        let job = ActiveImportJob(
            id: UUID(),
            serviceTitle: serviceTitle,
            serviceSystemImage: serviceSystemImage,
            serviceTint: serviceTint,
            folderName: folderName,
            primaryName: primaryName,
            fileCount: fileCount,
            fileNames: fileNames,
            startedAt: Date(),
            status: .running,
            completedAt: nil,
            errorMessage: nil
        )
        activeImportJobs.insert(job, at: 0)
        return job.id
    }

    /// Update a running import job with live per-file progress from the server
    /// (e.g. ManualImport's "Processing file 3 of 4").
    func updateImportJobProgress(id: UUID, currentIndex: Int, total: Int) {
        guard let index = activeImportJobs.firstIndex(where: { $0.id == id }) else { return }
        guard activeImportJobs[index].status == .running else { return }
        // Never let the counter go backwards (polls can briefly race).
        if let existing = activeImportJobs[index].currentIndex, currentIndex < existing { return }
        activeImportJobs[index].currentIndex = currentIndex
        activeImportJobs[index].progressTotal = total
    }

    func completeImportJob(id: UUID, succeeded: Bool, errorMessage: String? = nil) {
        guard let index = activeImportJobs.firstIndex(where: { $0.id == id }) else { return }
        activeImportJobs[index].status = succeeded ? .succeeded : .failed
        activeImportJobs[index].completedAt = Date()
        activeImportJobs[index].errorMessage = errorMessage
        if succeeded {
            // Auto-remove succeeded jobs after a short delay so they linger long enough
            // for the user to see them in the sheet, then disappear.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(45))
                self?.removeImportJob(id: id)
            }
        }
    }

    func removeImportJob(id: UUID) {
        activeImportJobs.removeAll { $0.id == id }
    }

    func clearFinishedImportJobs() {
        activeImportJobs.removeAll { $0.status != .running }
    }

    private func enqueue(_ banner: InAppBannerItem) {
        if coalesce(banner) { return }

        coalescingRunStart[banner.coalescingKey] = .now
        queuedBanners.append(banner)

        if currentBanner == nil {
            showNext()
        }
    }

    /// Folds a banner into the run already on screen or waiting, if there is one.
    ///
    /// Ten imports finishing in a row produced ten banners, each replacing the last,
    /// so the user watched a slot machine and could read none of them. Same title and
    /// style within the window means the same event happening repeatedly, so the run
    /// becomes one banner with a count. Returns true when the banner was absorbed.
    ///
    /// Progress banners are excluded: they are keyed and replaced in place by
    /// `replaceProgressWith…`, which is its own, more specific form of the same idea.
    private func coalesce(_ banner: InAppBannerItem) -> Bool {
        guard banner.style != .progress, banner.key == nil else { return false }
        let key = banner.coalescingKey

        guard let runStart = coalescingRunStart[key],
              Date.now.timeIntervalSince(runStart) < Self.coalescingWindow else { return false }

        if let index = queuedBanners.firstIndex(where: { $0.coalescingKey == key }) {
            queuedBanners[index] = queuedBanners[index].incrementingCoalescedCount()
            return true
        }

        if let currentBanner, currentBanner.coalescingKey == key {
            // Replace in place and restart the dismiss timer: the run is still
            // going, so the summary should stay up rather than expiring on the
            // first banner's clock.
            present(currentBanner.incrementingCoalescedCount())
            return true
        }

        return false
    }

    #if DEBUG
    /// How many banners are still waiting. A coalesced run must not leave the rest
    /// of its burst queued up behind the summary.
    var queuedBannerCountForTesting: Int { queuedBanners.count }
    #endif

    private func removeQueuedBanner(matching key: String) {
        queuedBanners.removeAll { $0.key == key }
    }

    private func showNext() {
        guard currentBanner == nil, !queuedBanners.isEmpty else { return }
        present(queuedBanners.removeFirst())
    }

    private func presentImmediately(_ banner: InAppBannerItem, requeueCurrent: Bool) {
        if let key = banner.key {
            removeQueuedBanner(matching: key)
        }
        dismissTask?.cancel()
        dismissTask = nil

        if requeueCurrent, let currentBanner {
            // Only suppress requeue if both keys are non-nil and equal
            let shouldSuppress = currentBanner.key != nil && banner.key != nil && currentBanner.key == banner.key
            if !shouldSuppress {
                queuedBanners.insert(currentBanner, at: 0)
            }
        }

        present(banner)
    }

    private func present(_ banner: InAppBannerItem) {
        currentBanner = banner
        dismissTask?.cancel()
        guard banner.automaticallyDismisses else {
            dismissTask = nil
            return
        }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4.5))
            guard !Task.isCancelled else { return }
            self?.dismissCurrentBanner()
        }
    }


    private func makeBanner(title: String, message: String, style: InAppBannerStyle, action: InAppBannerAction?) -> InAppBannerItem {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let systemImage: String
        let dismisses: Bool
        let showsProgress: Bool

        switch style {
        case .success:
            systemImage = "checkmark.circle.fill"
            dismisses = true
            showsProgress = false
        case .error:
            systemImage = "exclamationmark.triangle.fill"
            dismisses = true
            showsProgress = false
        case .progress:
            systemImage = "arrow.triangle.2.circlepath"
            dismisses = false
            showsProgress = true
        }

        return InAppBannerItem(
            title: trimmedTitle,
            message: trimmedMessage,
            systemImage: systemImage,
            style: style,
            action: action,
            key: nil,
            showsProgressView: showsProgress,
            automaticallyDismisses: dismisses
        )
    }

    private func appendLog(
        title: String,
        message: String,
        style: InAppBannerStyle,
        source: NotificationLogEntry.Source,
        destination: NotificationLogDestination? = nil
    ) {
        let entry = NotificationLogEntry(
            title: title,
            message: message,
            style: style,
            source: source,
            timestamp: Date(),
            destination: destination
        )
        recentNotifications.insert(entry, at: 0)
        if recentNotifications.count > 200 {
            recentNotifications.removeLast(recentNotifications.count - 200)
        }
        persistNotifications()
    }

    private func persistNotifications() {
        guard let data = try? JSONEncoder().encode(recentNotifications) else { return }
        UserDefaults.standard.set(data, forKey: Self.persistenceKey)
    }

    private static func loadPersistedNotifications() -> [NotificationLogEntry] {
        guard let data = UserDefaults.standard.data(forKey: persistenceKey),
              let entries = try? JSONDecoder().decode([NotificationLogEntry].self, from: data) else {
            return []
        }
        return entries
    }

    private static func loadLastReadDate() -> Date {
        let interval = UserDefaults.standard.double(forKey: lastReadKey)
        return interval > 0 ? Date(timeIntervalSince1970: interval) : .distantPast
    }
}

#if DEBUG
extension InAppNotificationCenter {
    convenience init(
        previewNotifications: [NotificationLogEntry],
        lastReadDate: Date = .distantPast
    ) {
        self.init()
        dismissTask?.cancel()
        dismissTask = nil
        currentBanner = nil
        queuedBanners = []
        recentNotifications = previewNotifications
        self.lastReadDate = lastReadDate
        isPresentingRecentNotifications = false
    }
}
#endif

struct InAppBannerAction {
    let label: String
    let handler: () -> Void
}

enum InAppBannerStyle: String, Codable, Sendable {
    case success
    case error
    case progress
}

/// A durable counterpart to a banner's in-memory closure action. Notification
/// history survives banner dismissal and app relaunch, so only stable app-level
/// destinations belong here.
enum NotificationLogDestination: String, Codable, Sendable {
    case series
    case movies
}

struct InAppBannerItem: Identifiable, @unchecked Sendable {
    let id = UUID()
    let title: String
    let message: String
    let systemImage: String
    let style: InAppBannerStyle
    let action: InAppBannerAction?
    let key: String?
    let showsProgressView: Bool
    let automaticallyDismisses: Bool
    /// How many events this banner stands for. 1 for an ordinary banner.
    let coalescedCount: Int
    /// The first message of a coalesced run, kept so that folding another event in
    /// rebuilds the summary from the original rather than from the last summary -
    /// otherwise a run reads "Us and 2 others and 3 others".
    let baseMessage: String

    init(
        title: String,
        message: String,
        systemImage: String,
        style: InAppBannerStyle,
        action: InAppBannerAction?,
        key: String?,
        showsProgressView: Bool,
        automaticallyDismisses: Bool,
        coalescedCount: Int = 1,
        baseMessage: String? = nil
    ) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.style = style
        self.action = action
        self.key = key
        self.showsProgressView = showsProgressView
        self.automaticallyDismisses = automaticallyDismisses
        self.coalescedCount = coalescedCount
        self.baseMessage = baseMessage ?? message
    }

    /// Groups banners that describe the same kind of event. Title and style, not the
    /// message: the message is what differs between the ten of them.
    var coalescingKey: String { "\(style.rawValue)|\(title)" }

    /// This banner, standing for one more event.
    func incrementingCoalescedCount() -> InAppBannerItem {
        let nextCount = coalescedCount + 1
        let others = nextCount - 1
        return InAppBannerItem(
            title: title,
            message: "\(baseMessage) and \(others) other\(others == 1 ? "" : "s")",
            systemImage: systemImage,
            style: style,
            action: action,
            key: key,
            showsProgressView: showsProgressView,
            automaticallyDismisses: automaticallyDismisses,
            coalescedCount: nextCount,
            baseMessage: baseMessage
        )
    }
}

/// What goes in the Alerts log.
///
/// The log is a record of what happened, not an echo of what the user just did.
/// Every push, every error and every outcome of long-running work is kept. A success
/// raised by the user's own tap ("Copied", "Saved", "Deleted") already showed as a
/// banner at the moment it happened, and logging it buried the events that came
/// from the servers. A success with a destination is about a title, so it stays.
/// Progress is not logged at all: running work lives under Happening now, and its
/// result is logged when it lands.
nonisolated enum NotificationLogPolicy {
    static func logs(
        style: InAppBannerStyle,
        source: NotificationLogEntry.Source,
        destination: NotificationLogDestination?,
        isOutcome: Bool
    ) -> Bool {
        switch style {
        case .error: true
        case .progress: false
        case .success: source == .system || destination != nil || isOutcome
        }
    }
}

/// The sheet's tabs, in pipeline order. Requests and Downloads are offered only
/// where they have content to hold: Requests when Seerr is set up, Downloads on the
/// tab chrome, where it has no tab of its own.
nonisolated enum NotificationSheetTab: String, CaseIterable, Identifiable, Sendable {
    case requests = "Requests"
    case downloads = "Downloads"
    case alerts = "Alerts"
    case actions = "Actions"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .requests: "film.stack"
        case .downloads: "tray.and.arrow.down"
        case .alerts: "bell"
        case .actions: "bolt"
        }
    }
}

nonisolated struct QuickActionRunRecord: Equatable, Sendable {
    let date: Date
    let succeeded: Bool
    let targetCount: Int
}

struct NotificationLogEntry: Identifiable, Codable, Sendable {
    enum Source: String, Codable, Sendable {
        case inApp = "In-App"
        case system = "System"
    }

    let id: UUID
    let title: String
    let message: String
    let style: InAppBannerStyle
    let source: Source
    let timestamp: Date
    let destination: NotificationLogDestination?

    init(
        title: String,
        message: String,
        style: InAppBannerStyle,
        source: Source,
        timestamp: Date,
        destination: NotificationLogDestination? = nil
    ) {
        self.id = UUID()
        self.title = title
        self.message = message
        self.style = style
        self.source = source
        self.timestamp = timestamp
        self.destination = destination
    }
}

extension InAppBannerItem: Equatable {
    static func == (lhs: InAppBannerItem, rhs: InAppBannerItem) -> Bool {
        lhs.id == rhs.id
    }
}

enum ImportJobTint: String, Sendable {
    case sonarr
    case radarr
    case generic
}

struct ActiveImportJob: Identifiable, Sendable {
    enum Status: String, Sendable { case running, succeeded, failed }

    let id: UUID
    let serviceTitle: String
    let serviceSystemImage: String
    let serviceTint: ImportJobTint
    let folderName: String
    let primaryName: String
    let fileCount: Int
    let fileNames: [String]
    let startedAt: Date
    var status: Status
    var completedAt: Date?
    var errorMessage: String?
    /// 1-based index of the file currently being processed by the server, if known.
    var currentIndex: Int?
    /// Total file count reported by the server's live progress, if known.
    var progressTotal: Int?

    /// The file name the server is currently processing, mapped from `currentIndex`.
    /// Falls back to the primary name when no live index is available.
    var currentName: String? {
        guard let currentIndex, currentIndex >= 1, currentIndex <= fileNames.count else { return nil }
        return fileNames[currentIndex - 1]
    }
}
