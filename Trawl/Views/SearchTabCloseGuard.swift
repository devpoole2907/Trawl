#if os(iOS)
import SwiftUI
import UIKit

/// Keeps iOS 27's search close button from leaving the Search tab.
///
/// iOS 27 only shows the bottom search field when search activation is tied to
/// the tab's selection (`tabViewSearchActivation(.searchTabSelection)`, see
/// `ContentView.searchTabActivatesSearch()`). The catch is that the field's X
/// then means "deselect the Search tab": UIKit hands it to the tab bar as a tap
/// on the previous tab, so closing search threw the user back to Library or
/// wherever they came from. On iOS 26 the X only closes search.
///
/// The X arrives as an ordinary user tab selection, so it passes through
/// `UITabBarControllerDelegate.tabBarController(_:shouldSelectTab:)`. While the
/// Search tab is showing its active field, the X is the only tab control on
/// screen (the other tabs are folded away), so a selection away from Search at
/// that moment is the X. The guard refuses that one selection and closes the
/// search controller instead, which leaves the Search tab up with its field
/// back at the bottom, as on iOS 26. Every other call goes to SwiftUI's own
/// delegate untouched, and a programmatic selection (a deep link, `go(to:)`)
/// never asks the delegate at all.
struct SearchTabCloseGuard: UIViewRepresentable {
    func makeUIView(context: Context) -> InstallerView { InstallerView() }
    func updateUIView(_ uiView: InstallerView, context: Context) { uiView.installSoon() }

    /// Finds the tab bar controller that hosts this view and wraps its delegate.
    final class InstallerView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            installSoon()
        }

        func installSoon() {
            guard window != nil else { return }
            // The hosting controller is attached to the tab bar controller only
            // after this view reaches the window.
            DispatchQueue.main.async { [weak self] in
                guard let self, let tabBarController = self.hostingTabBarController else { return }
                SearchTabCloseDelegate.install(on: tabBarController)
            }
        }

        private var hostingTabBarController: UITabBarController? {
            var responder: UIResponder? = self
            while let current = responder {
                if let controller = current as? UIViewController {
                    return controller.tabBarController
                }
                responder = current.next
            }
            return nil
        }
    }
}

extension View {
    /// Attach inside the Search tab's content; see `SearchTabCloseGuard`.
    @ViewBuilder
    func searchTabCloseStaysOnSearch() -> some View {
        if #available(iOS 27.0, *) {
            background(SearchTabCloseGuard().allowsHitTesting(false))
        } else {
            self
        }
    }
}

/// Sits in front of SwiftUI's tab bar delegate, forwarding everything to it.
final class SearchTabCloseDelegate: NSObject, UITabBarControllerDelegate {
    /// SwiftUI's own coordinator. UIKit holds delegates weakly and so does this;
    /// SwiftUI keeps its coordinator alive for as long as the TabView exists.
    nonisolated(unsafe) private weak var original: UITabBarControllerDelegate?
    private let searchIsActive: (UITabBarController) -> Bool
    private let closeSearch: (UITabBarController) -> Void

    init(
        original: UITabBarControllerDelegate?,
        searchIsActive: @escaping (UITabBarController) -> Bool = { tabBarController in
            !SearchTabCloseDelegate.activeSearchControllers(in: tabBarController).isEmpty
        },
        closeSearch: @escaping (UITabBarController) -> Void = { tabBarController in
            for controller in SearchTabCloseDelegate.activeSearchControllers(in: tabBarController) {
                controller.isActive = false
            }
        }
    ) {
        self.original = original
        self.searchIsActive = searchIsActive
        self.closeSearch = closeSearch
    }

    nonisolated(unsafe) private static var associationKey: UInt8 = 0

    /// Wraps the controller's current delegate once; later calls are no-ops
    /// unless SwiftUI has since replaced its delegate with a new one.
    static func install(on tabBarController: UITabBarController) {
        guard !(tabBarController.delegate is SearchTabCloseDelegate) else { return }
        let wrapper = SearchTabCloseDelegate(original: tabBarController.delegate)
        // The tab bar controller holds its delegate weakly, so it owns the wrapper.
        objc_setAssociatedObject(tabBarController, &associationKey, wrapper, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        tabBarController.delegate = wrapper
    }

    /// Whether moving from the selected tab to `tab` is the search field's X.
    static func isSearchClose(from current: UITab?, to tab: UITab, searchIsActive: Bool) -> Bool {
        current is UISearchTab && !(tab is UISearchTab) && searchIsActive
    }

    func tabBarController(_ tabBarController: UITabBarController, shouldSelectTab tab: UITab) -> Bool {
        if Self.isSearchClose(from: tabBarController.selectedTab, to: tab, searchIsActive: searchIsActive(tabBarController)) {
            closeSearch(tabBarController)
            return false
        }
        return original?.tabBarController?(tabBarController, shouldSelectTab: tab) ?? true
    }

    /// The selected tab's search controllers that are currently active.
    static func activeSearchControllers(in tabBarController: UITabBarController) -> [UISearchController] {
        func descendants(of controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap(descendants(of:))
        }
        guard let selected = tabBarController.selectedViewController else { return [] }
        return descendants(of: selected).compactMap { controller in
            guard let search = controller.navigationItem.searchController, search.isActive else { return nil }
            return search
        }
    }

    // MARK: Forwarding everything else to SwiftUI

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        (original?.responds(to: selector) ?? false) ? original : nil
    }
}
#endif
