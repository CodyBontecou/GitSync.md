import Foundation
import XCTest
@testable import Sync_md

final class ChangelogParserTests: XCTestCase {
    private let sample = """
    # Changelog

    Intro text that is not an entry.
    - Not an entry either: no version heading yet.

    ## [Unreleased]
    ### Added
    - Work in progress that must never show.

    ## [4.1.0] - 2026-11-30
    ### Fixed
    - Fixed thing (#452)
    ### Added
    - One line of plain text per change.
      ![Turning on Clinical Records](changelog-media/4.1.0-clinical.mp4 "video collapsed aspect=9:16 duration=0:14")
    - A wrapped entry that continues
      on the next line with [a link](https://example.com) and `code`.
    ### Changed
    - Changed thing ([#460](https://github.com/o/r/pull/460))

    ## [4.0.2] - 2026-11-29
    ### New Features
    - Typing a pattern.
      ![Pattern preview](pattern.mp4 "gif aspect=16:10")
      ![Second media is ignored](other.png)
    ### Security
    - Security note.
    ### Removed
    - Removed note.

    ## 3.0 - 2026-11-06
    ### Changed
    - Redesign.
      ![Screen](screen.png "collapsed")
    """

    func testParsesVersionsAndSkipsUnreleased() {
        let changelog = ChangelogParser.parse(sample)
        XCTAssertEqual(changelog.versions.map(\.version), ["4.1.0", "4.0.2", "3.0"])
        XCTAssertEqual(changelog.versions[0].date, "2026-11-30")
        XCTAssertFalse(changelog.versions.flatMap(\.sections).flatMap(\.entries).contains { $0.text.contains("Work in progress") })
        XCTAssertFalse(changelog.versions.flatMap(\.sections).flatMap(\.entries).contains { $0.text.contains("Not an entry") })
    }

    func testSectionsAreOrderedAddedChangedFixedThenOthers() {
        let changelog = ChangelogParser.parse(sample)
        XCTAssertEqual(changelog.versions[0].sections.map(\.kind), [.added, .changed, .fixed])
        // "New Features" maps to Added; Removed and Security follow Fixed.
        XCTAssertEqual(changelog.versions[1].sections.map(\.kind), [.added, .removed, .security])
    }

    func testMultiLineEntriesAreJoinedAndCleaned() {
        let added = ChangelogParser.parse(sample).versions[0].sections[0]
        XCTAssertEqual(added.entries.count, 2)
        XCTAssertEqual(added.entries[0].text, "One line of plain text per change.")
        XCTAssertEqual(added.entries[1].text, "A wrapped entry that continues on the next line with a link and code.")
    }

    func testStripsPullRequestReferences() {
        let sections = ChangelogParser.parse(sample).versions[0].sections
        XCTAssertEqual(sections[1].entries[0].text, "Changed thing")
        XCTAssertEqual(sections[2].entries[0].text, "Fixed thing")
        XCTAssertEqual(ChangelogParser.cleanText("Pull works (#12, #13) now"), "Pull works now")
        XCTAssertEqual(ChangelogParser.cleanText("Keeps (parenthetical) text"), "Keeps (parenthetical) text")
    }

    func testMediaFlags() throws {
        let versions = ChangelogParser.parse(sample).versions
        let video = try XCTUnwrap(versions[0].sections[0].entries[0].media)
        XCTAssertEqual(video.type, .video)
        XCTAssertEqual(video.path, "changelog-media/4.1.0-clinical.mp4")
        XCTAssertEqual(video.alt, "Turning on Clinical Records")
        XCTAssertTrue(video.collapsed)
        XCTAssertEqual(try XCTUnwrap(video.aspect), 9.0 / 16.0, accuracy: 0.0001)
        XCTAssertEqual(video.duration, "0:14")

        // `gif` tag on an mp4; at most one media per entry.
        let gif = try XCTUnwrap(versions[1].sections[0].entries[0].media)
        XCTAssertEqual(gif.type, .gif)
        XCTAssertEqual(gif.path, "pattern.mp4")
        XCTAssertFalse(gif.collapsed)
        XCTAssertEqual(try XCTUnwrap(gif.aspect), 1.6, accuracy: 0.0001)
        XCTAssertNil(gif.duration)

        // Type inferred from the extension.
        let image = try XCTUnwrap(versions[2].sections[0].entries[0].media)
        XCTAssertEqual(image.type, .image)
        XCTAssertTrue(image.collapsed)
        XCTAssertNil(image.aspect)
        XCTAssertEqual(ChangelogParser.inferType("a.gif"), .gif)
        XCTAssertEqual(ChangelogParser.inferType("a.mov"), .video)
    }

    func testMalformedInputDoesNotCrash() {
        let inputs = [
            "",
            "## [",
            "## []\n- x",
            "## [1.0] - not a date\n- entry without section",
            "### Added\n- orphan entry",
            "## [1.0]\n### Added\n  ![broken](\n- ![](\"\")\n-\n- \n",
            "## [2.0]\n```\n## [9.9]\n- inside a fence\n```\n### Fixed\n- real",
            String(repeating: "## [1.0]\n- a\n  ![x](y \"aspect=0:0 duration=\")\n", count: 50)
        ]
        for input in inputs {
            _ = ChangelogParser.parse(input)
        }
        let undated = ChangelogParser.parse("## [1.0] - not a date\n- entry without section")
        XCTAssertEqual(undated.versions.first?.date, nil)
        XCTAssertEqual(undated.versions.first?.sections.first?.kind, .changed)

        let fenced = ChangelogParser.parse("## [2.0]\n```\n## [9.9]\n- inside a fence\n```\n### Fixed\n- real")
        XCTAssertEqual(fenced.versions.map(\.version), ["2.0"])
        XCTAssertEqual(fenced.versions.first?.sections.first?.entries.map(\.text), ["real"])

        let zeroAspect = ChangelogParser.parse("## [1.0]\n- a\n  ![x](y.mp4 \"aspect=0:0 duration=\")")
        XCTAssertNil(zeroAspect.versions.first?.sections.first?.entries.first?.media?.aspect)
    }

    func testVersionOrderingAndLaunchSelection() {
        XCTAssertEqual(ChangelogVersionOrder.compare("3.0", "3.0.0"), .orderedSame)
        XCTAssertEqual(ChangelogVersionOrder.compare("3.0", "3.0.1"), .orderedAscending)
        XCTAssertEqual(ChangelogVersionOrder.compare("3.0.10", "3.0.9"), .orderedDescending)

        let changelog = ChangelogParser.parse("""
        ## [3.0.4] - 2026-11-30
        - d
        ## [3.0.3] - 2026-11-22
        - c
        ## [3.0] - 2026-11-06
        - b
        ## [2.5.1] - 2026-07-01
        - a
        """)
        XCTAssertEqual(changelog.versionsForLaunch(lastSeen: "2.5.1", currentVersion: "3.0.4").map(\.version),
                       ["3.0.4", "3.0.3", "3.0"])
        XCTAssertEqual(changelog.versionsForLaunch(lastSeen: "3.0.3", currentVersion: "3.0.3").map(\.version), [])
        // Newer changelog entries than the running app never show.
        XCTAssertEqual(changelog.versionsForLaunch(lastSeen: "3.0", currentVersion: "3.0.3").map(\.version), ["3.0.3"])
        // No seen key (pre-key install with app data): only the running version.
        XCTAssertEqual(changelog.versionsForLaunch(lastSeen: nil, currentVersion: "3.0.4").map(\.version), ["3.0.4"])
        XCTAssertEqual(changelog.versionsForLaunch(lastSeen: nil, currentVersion: "3.0.5").map(\.version), [])
    }

    /// Launch sheet and full history agree: nothing newer than the running version, in either.
    func testHistoryHidesVersionsNewerThanTheRunningApp() {
        let changelog = ChangelogParser.parse("""
        ## [Unreleased]
        - u
        ## [3.1.0] - 2026-12-10
        - next
        ## [3.0.4] - 2026-11-30
        - d
        ## [3.0.3] - 2026-11-22
        - c
        ## [3.0] - 2026-11-06
        - b
        """)
        XCTAssertEqual(changelog.versionsForHistory(currentVersion: "3.0.4").map(\.version), ["3.0.4", "3.0.3", "3.0"])
        XCTAssertEqual(changelog.versionsForHistory(currentVersion: "3.0.3").map(\.version), ["3.0.3", "3.0"])
        XCTAssertEqual(changelog.versionsForHistory(currentVersion: "3.1").map(\.version), ["3.1.0", "3.0.4", "3.0.3", "3.0"])
        XCTAssertEqual(changelog.versionsForHistory(currentVersion: "2.0").map(\.version), [])
        for current in ["3.0", "3.0.3", "3.0.4", "3.1.0"] {
            for seen in [nil, "2.5.1", "3.0", "3.0.3"] as [String?] {
                let history = Set(changelog.versionsForHistory(currentVersion: current).map(\.version))
                let launch = changelog.versionsForLaunch(lastSeen: seen, currentVersion: current).map(\.version)
                XCTAssertTrue(history.isSuperset(of: launch), "\(seen ?? "nil") -> \(current): \(launch)")
            }
        }
        XCTAssertEqual(changelog.versionsForLaunch(lastSeen: "3.0.3", currentVersion: "3.0.4").map(\.version), ["3.0.4"])
    }

    func testLaunchTriggerUsesTheExistingSeenKey() {
        let suite = "ChangelogParserTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let changelog = ChangelogParser.parse("## [3.0.4]\n- d\n## [3.0.3]\n- c")

        XCTAssertEqual(AppReleaseNotes.latestSeenVersionKey, "Notelet.LatestSeenAppVersion")
        defaults.set("3.0.3", forKey: "Notelet.LatestSeenAppVersion")
        XCTAssertEqual(AppReleaseNotes.versionsForHomePage(
            hasExistingAppData: true, changelog: changelog, currentVersion: "3.0.4", defaults: defaults
        ).map(\.version), ["3.0.4"])
        XCTAssertTrue(AppReleaseNotes.versionsForHomePage(
            hasExistingAppData: false, changelog: changelog, currentVersion: "3.0.4", defaults: defaults
        ).isEmpty)
        defaults.set("3.0.4", forKey: "Notelet.LatestSeenAppVersion")
        XCTAssertTrue(AppReleaseNotes.versionsForHomePage(
            hasExistingAppData: true, changelog: changelog, currentVersion: "3.0.4", defaults: defaults
        ).isEmpty)
    }

    func testBundledChangelogParses() throws {
        let url = try XCTUnwrap(AppReleaseNotes.changelogURL(preferredLanguages: ["en-US"]))
        let changelog = ChangelogParser.parse(try String(contentsOf: url, encoding: .utf8))
        XCTAssertGreaterThanOrEqual(changelog.versions.count, 5)
        XCTAssertFalse(changelog.versions.contains { $0.version.lowercased() == "unreleased" })
        // Notes for a release go straight under `## [X.Y.Z]` (date optional); the app hides them
        // until it runs that version. CI also checks this: scripts/check_changelog_versions.py.
        let current = try XCTUnwrap(AppReleaseNotes.currentVersion)
        XCTAssertTrue(
            changelog.versions.contains { ChangelogVersionOrder.compare($0.version, current) == .orderedSame },
            "CHANGELOG.md has no `## [\(current)]` entry; add release notes for \(current) (date optional)"
        )
        let media = changelog.versions.flatMap(\.sections).flatMap(\.entries).compactMap(\.media)
        XCTAssertFalse(media.isEmpty)
        for item in media {
            XCTAssertNotNil(AppReleaseNotes.mediaURL(for: item.path), "Missing bundled media \(item.path)")
        }
    }
}
