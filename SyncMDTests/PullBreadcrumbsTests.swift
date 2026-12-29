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
}
