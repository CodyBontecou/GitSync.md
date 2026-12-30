import Foundation
import XCTest
@testable import Sync_md

/// Issue #520: the local-changes scan hashes every downloaded LFS file. It
/// ignored cancellation, so when iOS ended a pull's background time the scan
/// ran on, the app was suspended mid-pull and could then be terminated.
final class PullScanCancellationTests: XCTestCase {
    private var root: URL!
    private var bare: String { root.appendingPathComponent("remote.git").path }
    private var vault: URL { root.appendingPathComponent("vault", isDirectory: true) }
    /// Takes well over `limit` to hash in full. Sparse, so it uses no disk.
    private let hugeSize: UInt64 = 40 << 30
    private let limit: TimeInterval = 4

    override func setUpWithError() throws {
        _ = PullBreadcrumbs.takeInterrupted()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("scan-cancellation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: "a", count: 64))\nsize \(hugeSize)\n"
        _ = try UITestGitFixtures.commitToBare(atPath: bare, files: [
            ".gitattributes": Data("*.bin filter=lfs diff=lfs merge=lfs -text\n".utf8),
            "huge.bin": Data(pointer.utf8),
            "a.md": Data("one\n".utf8),
        ], message: "Base")
        try UITestGitFixtures.clone(fromBareAtPath: bare, toWorktreeAtPath: vault.path)
        _ = try UITestGitFixtures.commitToBare(atPath: bare, files: ["a.md": Data("two\n".utf8)], message: "Next")
    }

    override func tearDownWithError() throws {
        _ = PullBreadcrumbs.takeInterrupted()
        try? FileManager.default.removeItem(at: root)
    }

    private func makeHugeFile() throws {
        let handle = try FileHandle(forWritingTo: vault.appendingPathComponent("huge.bin"))
        try handle.truncate(atOffset: hugeSize)
        try handle.close()
    }

    func testHashingStopsBetweenChunksOnceCancelled() throws {
        try makeHugeFile()
        var checks = 0
        XCTAssertThrowsError(try GitLFSPointer.sha256HexAndSize(
            forFileAt: vault.appendingPathComponent("huge.bin"),
            isCancelled: { checks += 1; return checks > 3 }
        )) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(checks, 4)
    }

    func testCancellingAPullDuringTheScanStopsItPromptly() async throws {
        try makeHugeFile()
        let git = LocalGitService(localURL: vault)
        let pull = Task { try await git.executePullOnly(pat: "", expectedBranch: "main") }

        let deadline = Date().addingTimeInterval(20)
        while PullBreadcrumbs.current().first?.stage != "scan", Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(PullBreadcrumbs.current().first?.stage, "scan")
        try await Task.sleep(for: .milliseconds(200))

        let cancelled = Date()
        pull.cancel()
        do {
            _ = try await pull.value
            XCTFail("A pull cancelled during the scan should not complete")
        } catch {
            XCTAssertTrue(error.isCancellation, "\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), limit)
        XCTAssertTrue(PullBreadcrumbs.current().isEmpty)
        XCTAssertEqual(try String(contentsOf: vault.appendingPathComponent("a.md"), encoding: .utf8), "one\n")
    }

    func testCancellingTheFastForwardScanStopsItPromptly() async throws {
        let git = LocalGitService(localURL: vault)
        let plan = try await git.pullPlan(pat: "")
        XCTAssertEqual(plan.behindBy, 1)
        try makeHugeFile()
        let step = Task { try await git.setAsideIncomingUntrackedChanges(branch: "main") }
        try await Task.sleep(for: .milliseconds(500))

        let cancelled = Date()
        step.cancel()
        do {
            _ = try await step.value
            XCTFail("A step cancelled during its scan should not complete")
        } catch {
            XCTAssertTrue(error.isCancellation, "\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), limit)
    }
}
