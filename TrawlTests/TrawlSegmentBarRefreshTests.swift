//
//  TrawlSegmentBarRefreshTests.swift
//  TrawlTests
//
//  A segment bar must never be pull-to-refreshable. The bar clears the refresh
//  action it inherits rather than relying on every screen ordering `.refreshable`
//  inside its `safeAreaInset`, which was fixed and broken again every few commits.
//

import SwiftUI
import Testing
@testable import Trawl

@Suite("Segment bar refresh")
@MainActor
struct TrawlSegmentBarRefreshTests {

    /// The guard depends on `EnvironmentValues.refresh` being writable at runtime.
    /// If a SwiftUI release changes that, the bar quietly becomes refreshable again;
    /// this is what says so.
    @Test("The bar can clear an inherited refresh action")
    func refreshKeyPathIsWritable() {
        #expect(RefusesInheritedRefresh.refreshKeyPath != nil)
    }
}
