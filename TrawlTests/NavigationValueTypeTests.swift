//
//  NavigationValueTypeTests.swift
//  TrawlTests
//
//  More, Calendar and the iPad sidebar push onto stacks whose path is typed
//  `[MoreDestination]`. A typed path silently drops a `NavigationLink(value:)` of
//  any other type: the row highlights and nothing happens. Calendar's releases and
//  then Categories, Tags & Scripts both shipped that way. Nothing at runtime says
//  so, which is why this reads the source instead.
//

import Foundation
import Testing

@Suite("Navigation value types")
struct NavigationValueTypeTests {

    /// Every value type a screen registers with `navigationDestination(for:)`, and
    /// why its links can actually push. A new type fails until it is added here,
    /// after checking which stack the screen sits in.
    ///
    /// If the screen can be reached from More, Calendar or the iPad sidebar, a value
    /// link will not push there: use `NavigationLink { destination } label:` or
    /// `navigationDestination(item:)` instead (see `ArrCalendarView`'s
    /// `pushingCalendarScreen` and `DownloadOrganizationManagementView`).
    private static let reviewed: [String: String] = [
        "MoreDestination": "The element type of the More, Calendar and sidebar paths.",
        "ArrMediaDestination": "Pushed by value only on stacks that accept it: the Library tab's untyped stack and Search's NavigationPath. Screens inside More (Calendar, Missing) open it by selection instead.",
        "ArrMergeKey": "Library rows, on the Library tab's untyped stack.",
        "WelcomeStep": "WelcomeFlowView owns its stack, typed [WelcomeStep].",
        "String": "RemotePathBrowserView, inside the folder picker sheet's own untyped stack."
    ]

    @Test("Every navigation value type has been checked against the stack it is pushed on")
    func everyValueTypeIsReviewed() throws {
        let registered = try Self.registeredValueTypes()
        // A scan that found nothing would pass for the wrong reason.
        #expect(registered["MoreDestination"] != nil, "The source scan found nothing; check the path to the app sources.")

        let unreviewed = registered.filter { Self.reviewed[$0.key] == nil }
        for (type, files) in unreviewed.sorted(by: { $0.key < $1.key }) {
            Issue.record("""
            navigationDestination(for: \(type).self) in \(files.sorted().joined(separator: ", ")) is not reviewed. \
            Value links of this type do nothing on a stack typed [MoreDestination] (More, Calendar, the iPad sidebar). \
            Use a destination NavigationLink or navigationDestination(item:) there, or add it to `reviewed` with the stack it lives on.
            """)
        }
    }

    @Test("No reviewed type is left behind once its last use is gone")
    func reviewedTypesAreStillUsed() throws {
        let registered = try Self.registeredValueTypes()
        let stale = Set(Self.reviewed.keys).subtracting(registered.keys)
        #expect(stale.isEmpty, "Remove from `reviewed`: \(stale.sorted())")
    }

    // MARK: Source scan

    private static var appSources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Trawl")
    }

    /// Type name -> files that register it.
    private static func registeredValueTypes() throws -> [String: Set<String>] {
        let pattern = try NSRegularExpression(pattern: #"navigationDestination\(\s*for:\s*([A-Za-z_][A-Za-z0-9_.]*)\.self"#)
        var found: [String: Set<String>] = [:]
        let files = FileManager.default.enumerator(at: appSources, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                let line = String(line)
                let range = NSRange(line.startIndex..., in: line)
                for match in pattern.matches(in: line, range: range) {
                    guard let typeRange = Range(match.range(at: 1), in: line) else { continue }
                    found[String(line[typeRange]), default: []].insert(url.lastPathComponent)
                }
            }
        }
        return found
    }
}
