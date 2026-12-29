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

    func testChecksumOfLargeFileMatchesKnownDigest() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sha-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data(repeating: 0x61, count: 5 * 1024 * 1024 + 17)
        try data.write(to: url)
        let result = try GitLFSPointer.sha256HexAndSize(forFileAt: url)
        XCTAssertEqual(result.size, Int64(data.count))
        XCTAssertEqual(result.oid, GitLFSPointer.sha256Hex(for: data))
    }
}
