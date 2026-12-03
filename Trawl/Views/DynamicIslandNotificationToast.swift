#if os(iOS)
import SwiftUI
import UIKit

/// The hardware the island-style banner grows out of.
///
/// There is no public API for a screen's camera cutout, so this is read from the
/// geometry the system does report. A top safe area of 59 or more is the centred
/// Dynamic Island every recent iPhone has. The folded iPhone Duo's outer screen has
/// a round camera in its top-right corner instead, above a status bar that runs
/// down the right edge - its top safe area is small, so it used to get the plain
/// banner. Open, the Duo's inner screen has no cutout and keeps the plain banner.
enum CameraCutout: Equatable {
    /// The centred pill. `topOffset` is where its top edge sits.
    case island(topOffset: CGFloat)
    /// A round camera; the rect is in the overlay's coordinates.
    case punchHole(CGRect)

    /// The folded Duo's outer screen in portrait, in points.
    static let duoOuterScreen = CGSize(width: 466, height: 678)
    /// Measured on the iPhone Duo simulator (iOS 27.1), outer screen, portrait.
    static let duoPunchHole = CGRect(x: 399.7, y: 29.3, width: 36.6, height: 36.6)

    static func detect(screenSize: CGSize, safeAreaTop: CGFloat) -> CameraCutout? {
        if isDuoOuterScreen(screenSize) {
            return .punchHole(duoPunchHole)
        }
        if safeAreaTop >= 59 {
            return .island(topOffset: 11 + (safeAreaTop - 59))
        }
        return nil
    }

    /// Whether `screenSize` is the folded Duo's outer screen. Its toolbar buttons
    /// sit in a rail down the right edge, so the navigation bar is left nearly
    /// empty and a `.principal` title drifts to the middle.
    static func isDuoOuterScreen(_ screenSize: CGSize) -> Bool {
        abs(screenSize.width - duoOuterScreen.width) < 1 && abs(screenSize.height - duoOuterScreen.height) < 1
    }

    /// The foreground scene's screen, for views that have no window geometry of
    /// their own to hand (a sheet is smaller than its screen).
    @MainActor static var currentScreenSize: CGSize? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.screen.bounds.size
    }

    var collapsedSize: CGSize {
        switch self {
        case .island: CGSize(width: 120, height: 36)
        case .punchHole(let rect): rect.size
        }
    }

    var top: CGFloat {
        switch self {
        case .island(let topOffset): topOffset
        case .punchHole(let rect): rect.minY
        }
    }

    /// The shape's top edge for a capsule `width` x `height` centred at `centreX`.
    /// A centred island is always inside its pill. A corner camera sits under the
    /// capsule's rounded end, and at the cutout's own top that end is cut away
    /// just short of the camera, so a sliver of it showed outside the banner.
    /// Lift the capsule just enough to keep the camera (plus a hairline) inside.
    func top(width: CGFloat, height: CGFloat, centreX: CGFloat) -> CGFloat {
        guard case .punchHole(let rect) = self else { return top }
        let radius = min(width, height) / 2
        let cornerCentreX = centreX + width / 2 - radius
        let reach = radius - rect.width / 2 - Self.cameraMargin
        let dx = abs(rect.midX - cornerCentreX)
        // Too small to clear the margin (the first frames, when the shape is
        // little bigger than the camera): line the end up with the camera.
        let dy = reach > dx ? (reach * reach - dx * dx).squareRoot() : 0
        // The end's centre may sit at most `dy` below the camera's.
        return max(0, min(rect.minY, rect.midY + dy - radius))
    }

    private static let cameraMargin: CGFloat = 1.5

    /// Where the shape's centre sits horizontally at `progress`, for a container
    /// `width` wide. The island is centred throughout; a corner camera slides its
    /// banner from the corner to the middle as it opens.
    func centreX(progress: CGFloat, in width: CGFloat) -> CGFloat {
        switch self {
        case .island: width / 2
        case .punchHole(let rect): rect.midX + (width / 2 - rect.midX) * progress
        }
    }
}

struct DynamicIslandNotificationToast: View {
    let notificationCenter: InAppNotificationCenter
    let cutout: CameraCutout
    let presentationChanged: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var displayedBanner: InAppBannerItem?
    /// The banner's natural height at full width, measured from a hidden copy of
    /// the content. Measuring a *separate* instance is what keeps this from
    /// feeding back on itself: the copy is laid out with a free vertical axis, so
    /// its height never depends on the height being computed from it.
    @State private var measuredContentHeight: CGFloat = Self.minimumExpandedHeight
    @State private var presentationProgress: CGFloat = 0
    @State private var expansionTask: Task<Void, Never>?
    @State private var clearBannerTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            let expandedWidth = geometry.size.width - 20
            // Was a flat 90, which is why a long message could only truncate. The
            // floor keeps a one-line banner pixel-identical to before.
            let expandedHeight = min(
                max(measuredContentHeight, Self.minimumExpandedHeight),
                Self.maximumExpandedHeight
            )
            let collapsedWidth = cutout.collapsedSize.width
            let collapsedHeight = cutout.collapsedSize.height
            let cappedProgress = max(min(presentationProgress, 1), 0)
            let layoutProgress = reduceMotion ? (cappedProgress > 0 ? 1 : 0) : cappedProgress
            let width = collapsedWidth + ((expandedWidth - collapsedWidth) * layoutProgress)
            let height = collapsedHeight + ((expandedHeight - collapsedHeight) * layoutProgress)
            let scaleX = reduceMotion ? 1 : width / expandedWidth
            let scaleY = reduceMotion ? 1 : height / expandedHeight
            let centreX = cutout.centreX(progress: layoutProgress, in: geometry.size.width)
            let topOffset = cutout.top(width: width, height: height, centreX: centreX)
            let leadingOffset = centreX - geometry.size.width / 2
            let isPresented = cappedProgress > 0

            ZStack {
                DynamicIslandNotificationEffect(
                    progress: cappedProgress,
                    width: width,
                    height: height
                ) {
                    if let displayedBanner {
                        // No action affordance: every notification is tappable now,
                        // so a chevron on only some of them advertised a difference
                        // that no longer exists.
                        DynamicIslandNotificationContent(item: displayedBanner)
                        .frame(width: expandedWidth, height: expandedHeight)
                        .scaleEffect(x: scaleX, y: scaleY)
                    }
                }
                .offset(x: leadingOffset, y: topOffset)
                .animation(
                    reduceMotion ? .easeOut(duration: 0.15) : .linear(duration: 0.02).delay(isPresented ? 0 : 0.26)
                ) { content in
                    content.opacity(isPresented ? 1 : 0)
                }
                .contentShape(.rect)
                .gesture(dismissGesture)
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .global)
                } action: { frame in
                    notificationCenter.bannerFrame = isPresented ? frame : .zero
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
            // A background never influences its parent's size, so the measuring
            // copy can be laid out at full width without disturbing the layout it
            // is measuring for.
            .background(alignment: .topLeading) {
                if let displayedBanner {
                    DynamicIslandNotificationContent(item: displayedBanner)
                        .frame(width: expandedWidth)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .allowsHitTesting(false)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { height in
                            measuredContentHeight = height
                        }
                }
            }
            .animation(
                reduceMotion
                    ? .linear(duration: 0)
                    : (isPresented ? .bouncy(duration: 0.3, extraBounce: 0) : .smooth(duration: 0.28)),
                value: presentationProgress
            )
        }
        .onChange(of: notificationCenter.currentBanner, initial: true) { _, newBanner in
            updatePresentation(with: newBanner)
        }
        .onDisappear {
            expansionTask?.cancel()
            clearBannerTask?.cancel()
            presentationChanged(false)
            notificationCenter.bannerFrame = .zero
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            activateNotification()
        }
    }

    /// A one-line banner keeps the height it has always had.
    static let minimumExpandedHeight: CGFloat = 90
    /// Past this the message truncates rather than the banner swallowing the
    /// screen - four lines of caption plus the title and insets.
    static let maximumExpandedHeight: CGFloat = 190

    private var dismissGesture: some Gesture {
        DragGesture()
            .onEnded { value in
                if value.translation.height < 0 {
                    notificationCenter.dismissCurrentBanner()
                } else if abs(value.translation.height) < 8, abs(value.translation.width) < 8 {
                    activateNotification()
                }
            }
    }

    private func updatePresentation(with banner: InAppBannerItem?) {
        expansionTask?.cancel()
        clearBannerTask?.cancel()

        if let banner {
            displayedBanner = banner
            presentationChanged(true)
            if presentationProgress == 1 {
                return
            }

            expansionTask = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled else { return }
                presentationProgress = 1
            }
        } else {
            presentationProgress = 0
            notificationCenter.bannerFrame = .zero
            clearBannerTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(340))
                guard !Task.isCancelled else { return }
                displayedBanner = nil
                presentationChanged(false)
            }
        }
    }

    private func activateNotification() {
        notificationCenter.activateCurrentBanner()
    }
}
#endif
