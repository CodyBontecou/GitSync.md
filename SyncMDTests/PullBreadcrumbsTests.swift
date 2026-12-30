import XCTest
@testable import Sync_md

final class PullBreadcrumbsTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("breadcrumbs-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    func testUnfinishedPullIsReportedWithLastStageOnce() {
        PullBreadcrumbs.stage("fetch", repositoryPath: "/vault/a", fileURL: fileURL)
        PullBreadcrumbs.stage("LFS download", repositoryPath: "/vault/a", fileURL: fileURL)

        let interrupted = PullBreadcrumbs.takeInterrupted(fileURL: fileURL)
        XCTAssertEqual(interrupted.map(\.stage), ["LFS download"])
        XCTAssertEqual(interrupted.first?.repositoryPath, "/vault/a")
        XCTAssertTrue(PullBreadcrumbs.takeInterrupted(fileURL: fileURL).isEmpty)
    }

    func testFinishedPullLeavesNothing() {
        PullBreadcrumbs.stage("checkout", repositoryPath: "/vault/a", fileURL: fileURL)
        PullBreadcrumbs.end(repositoryPath: "/vault/a", fileURL: fileURL)
        XCTAssertTrue(PullBreadcrumbs.takeInterrupted(fileURL: fileURL).isEmpty)
    }

    func testRepositoriesAreTrackedIndependently() {
        PullBreadcrumbs.stage("fetch", repositoryPath: "/vault/a", fileURL: fileURL)
        PullBreadcrumbs.stage("checkout", repositoryPath: "/vault/b", fileURL: fileURL)
        PullBreadcrumbs.end(repositoryPath: "/vault/a", fileURL: fileURL)
        XCTAssertEqual(PullBreadcrumbs.takeInterrupted(fileURL: fileURL).map(\.repositoryPath), ["/vault/b"])
    }

    @MainActor
    func testLeftoverBreadcrumbGivesOneLogEntryWithTheStageAndIsNotRepeated() {
        PullBreadcrumbs.stage("LFS checksum", repositoryPath: "/vault/notes", fileURL: fileURL)
        let logger = DebugLogger.shared
        let before = logger.entries.count

        PullBreadcrumbs.reportInterruptedPulls(fileURL: fileURL, logger: logger)
        let added = Array(logger.entries.dropFirst(before))
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(added.first?.level, .error)
        XCTAssertEqual(added.first?.category, "pull")
        XCTAssertEqual(added.first?.repoName, "notes")
        XCTAssertTrue(added.first?.message.contains("LFS checksum") == true, added.first?.message ?? "")

        // The next launch finds nothing left to report.
        PullBreadcrumbs.reportInterruptedPulls(fileURL: fileURL, logger: logger)
        XCTAssertEqual(logger.entries.count, before + 1)
    }

    @MainActor
    func testNoBreadcrumbMeansNoLogEntry() {
        let before = DebugLogger.shared.entries.count
        PullBreadcrumbs.reportInterruptedPulls(fileURL: fileURL, logger: DebugLogger.shared)
        XCTAssertEqual(DebugLogger.shared.entries.count, before)
    }

    func testVitalsFollowMemoryAndAppStateUntilThePullStops() throws {
        defer { PullBreadcrumbs.setInBackground(false, fileURL: fileURL) }
        let start = Date(timeIntervalSince1970: 1_000)
        PullBreadcrumbs.setInBackground(false, fileURL: fileURL, now: start)
        PullBreadcrumbs.stage("scan", repositoryPath: "/vault/a", fileURL: fileURL, now: start)
        XCTAssertEqual(PullBreadcrumbs.current(fileURL: fileURL).first?.vitals?.inBackground, false)

        PullBreadcrumbs.setInBackground(true, fileURL: fileURL, now: start.addingTimeInterval(30))
        let record = try XCTUnwrap(PullBreadcrumbs.current(fileURL: fileURL).first)
        let vitals = try XCTUnwrap(record.vitals)
        XCTAssertEqual(record.stage, "scan")
        XCTAssertEqual(record.date, start, "The stage's own start time is kept")
        XCTAssertEqual(vitals.date, start.addingTimeInterval(30))
        XCTAssertTrue(vitals.inBackground)
        XCTAssertGreaterThan(vitals.memoryMB, 0)
        XCTAssertGreaterThanOrEqual(vitals.peakMemoryMB, vitals.memoryMB)
        XCTAssertTrue(PullBreadcrumbs.detail(for: record).contains("in the background"))
    }

    func testRefreshingVitalsNeverCreatesABreadcrumb() {
        PullBreadcrumbs.refreshVitals(fileURL: fileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testBreadcrumbFromAnOlderBuildStillReads() throws {
        let old = #"{"/vault/a":{"repositoryPath":"/vault/a","stage":"fetch","date":1000}}"#
        try Data(old.utf8).write(to: fileURL)
        let record = try XCTUnwrap(PullBreadcrumbs.takeInterrupted(fileURL: fileURL).first)
        XCTAssertEqual(record.stage, "fetch")
        XCTAssertNil(record.vitals)
        XCTAssertFalse(PullBreadcrumbs.detail(for: record).contains("Memory"))
    }
}
