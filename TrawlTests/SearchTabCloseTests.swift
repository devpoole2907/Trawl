//
//  SearchTabCloseTests.swift
//  TrawlTests
//
//  On iOS 27 the bottom search field's X reaches the tab bar as a tap on the
//  previous tab, so closing search left the Search tab. `SearchTabCloseDelegate`
//  sits in front of SwiftUI's tab bar delegate and turns that one selection into
//  "close search, stay here". These drive the real delegate method on a real
//  `UITabBarController`; whether search is active is the one input supplied,
//  because a search controller only becomes active in a window.
//

import Testing
import UIKit
@testable import Trawl

@MainActor
@Suite("Search tab close button")
struct SearchTabCloseTests {

    @MainActor
    private final class RecordingDelegate: NSObject, UITabBarControllerDelegate {
        var asked: [String] = []
        var answer = true
        var didSelect = 0

        func tabBarController(_ tabBarController: UITabBarController, shouldSelectTab tab: UITab) -> Bool {
            asked.append(tab.identifier)
            return answer
        }

        func tabBarController(_ tabBarController: UITabBarController, didSelectTab selectedTab: UITab, previousTab: UITab?) {
            didSelect += 1
        }
    }

    @MainActor
    private struct Fixture {
        let controller = UITabBarController()
        let library = UITab(title: "Library", image: nil, identifier: "library") { _ in UIViewController() }
        let search = UISearchTab { _ in UIViewController() }
        let swiftUI = RecordingDelegate()

        init() {
            controller.tabs = [library, search]
        }
    }

    private func guardDelegate(_ fixture: Fixture, searchIsActive: Bool, closed: @escaping () -> Void) -> SearchTabCloseDelegate {
        SearchTabCloseDelegate(
            original: fixture.swiftUI,
            searchIsActive: { _ in searchIsActive },
            closeSearch: { _ in closed() }
        )
    }

    @Test("The X on an active search closes it and keeps the Search tab")
    func closeStaysOnSearch() {
        let fixture = Fixture()
        fixture.controller.selectedTab = fixture.search
        var closed = 0
        let delegate = guardDelegate(fixture, searchIsActive: true) { closed += 1 }

        #expect(delegate.tabBarController(fixture.controller, shouldSelectTab: fixture.library) == false)
        #expect(closed == 1)
        // SwiftUI is never told about a selection that did not happen.
        #expect(fixture.swiftUI.asked.isEmpty)
    }

    @Test("With search closed, leaving the Search tab is SwiftUI's call")
    func inactiveSearchLeavesNormally() {
        let fixture = Fixture()
        fixture.controller.selectedTab = fixture.search
        fixture.swiftUI.answer = false
        var closed = 0
        let delegate = guardDelegate(fixture, searchIsActive: false) { closed += 1 }

        // SwiftUI's answer comes back unchanged, whichever it is.
        #expect(delegate.tabBarController(fixture.controller, shouldSelectTab: fixture.library) == false)
        fixture.swiftUI.answer = true
        #expect(delegate.tabBarController(fixture.controller, shouldSelectTab: fixture.library) == true)
        #expect(fixture.swiftUI.asked == ["library", "library"])
        #expect(closed == 0)
    }

    @Test("Selecting Search from another tab is untouched")
    func enteringSearchIsForwarded() {
        let fixture = Fixture()
        fixture.controller.selectedTab = fixture.library
        var closed = 0
        // Even if some other screen's search is active, this is not the X.
        let delegate = guardDelegate(fixture, searchIsActive: true) { closed += 1 }

        #expect(delegate.tabBarController(fixture.controller, shouldSelectTab: fixture.search) == true)
        #expect(fixture.swiftUI.asked == [fixture.search.identifier])
        #expect(closed == 0)
    }

    @Test("Installing wraps SwiftUI's delegate once and forwards what it does not handle")
    func installForwardsEverythingElse() throws {
        let fixture = Fixture()
        fixture.controller.delegate = fixture.swiftUI

        SearchTabCloseDelegate.install(on: fixture.controller)
        let installed = try #require(fixture.controller.delegate as? SearchTabCloseDelegate)
        SearchTabCloseDelegate.install(on: fixture.controller)
        #expect(fixture.controller.delegate === installed, "A second install must not wrap the wrapper.")

        let didSelect = #selector(UITabBarControllerDelegate.tabBarController(_:didSelectTab:previousTab:))
        #expect(installed.responds(to: didSelect))
        (installed as UITabBarControllerDelegate).tabBarController?(fixture.controller, didSelectTab: fixture.library, previousTab: nil)
        #expect(fixture.swiftUI.didSelect == 1)

        // Not implemented by either, so UIKit must not be told it is.
        let animator = #selector(UITabBarControllerDelegate.tabBarController(_:animationControllerForTransitionFrom:to:))
        #expect(!installed.responds(to: animator))
    }
}
