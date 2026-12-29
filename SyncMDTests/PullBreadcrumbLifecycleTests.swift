import Foundation
import XCTest
@testable import Sync_md

/// Issue #520: a pull records its stage on disk and clears it when it ends,
/// whether it succeeds, throws or is cancelled. Only a process that dies
/// mid-pull may leave one behind. Real libgit2 repositories with a local bare
/// remote; the pull uses the app's real breadcrumb file.
final class PullBreadcrumbLifecycleTests: XCTestCase {
    private var root: URL!
    private var bare: String { root.appendingPathComponent("remote.git").path }
    private var vault: URL { root.appendingPathComponent("vault", isDirectory: true) }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stages: [String] = []
        func record() {
            let current = PullBreadcrumbs.current().map(\.stage)
            lock.lock(); stages += current; lock.unlock()
        }
        var seen: [String] { lock.lock(); defer { lock.unlock() }; return stages }
    }

    private final class TaskBox: @unchecked Sendable {
        var task: Task<PullExecutionResult, Error>?
    }

    override func setUpWithError() throws {
        _ = PullBreadcrumbs.takeInterrupted()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pull-breadcrumbs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try UITestGitFixtures.commitToBare(atPath: bare, files: ["a.md": Data("one\n".utf8)], message: "Base")
        try UITestGitFixtures.clone(fromBareAtPath: bare, toWorktreeAtPath: vault.path)
        _ = try UITestGitFixtures.commitToBare(atPath: bare, files: ["a.md": Data("two\n".utf8)], message: "Next")
    }

    override func tearDownWithError() throws {
        _ = PullBreadcrumbs.takeInterrupted()
        try? FileManager.default.removeItem(at: root)
    }

    func testBreadcrumbIsWrittenDuringCheckoutAndClearedAfterSuccess() async throws {
        let recorder = Recorder()
        let git = LocalGitService(localURL: vault, pullOnlyBeforeFinalCheckout: { recorder.record() })

        let execution = try await git.executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(execution.pullResult?.updated, true)
        XCTAssertEqual(recorder.seen, ["checkout"], "The stage on disk while checking out")
        XCTAssertTrue(PullBreadcrumbs.current().isEmpty)
    }

    func testBreadcrumbIsClearedWhenThePullThrows() async throws {
        try FileManager.default.removeItem(atPath: bare)
        let git = LocalGitService(localURL: vault)

        do {
            _ = try await git.executePullOnly(pat: "", expectedBranch: "main")
            XCTFail("Fetching from a missing remote should throw")
        } catch {
            // expected
        }

        XCTAssertTrue(PullBreadcrumbs.current().isEmpty)
    }

    func testBreadcrumbIsClearedWhenThePullIsCancelled() async throws {
        let recorder = Recorder()
        let box = TaskBox()
        let git = LocalGitService(localURL: vault, pullOnlyBeforeCheckout: {
            recorder.record()
            box.task?.cancel()
        })
        box.task = Task { try await git.executePullOnly(pat: "", expectedBranch: "main") }

        do {
            _ = try await box.task!.value
            XCTFail("A pull cancelled before checkout should not complete")
        } catch {
            XCTAssertTrue(error.isCancellation, "\(error)")
        }

        XCTAssertEqual(recorder.seen, ["fast-forward"], "Cancelled after the fast-forward stage began")
        XCTAssertTrue(PullBreadcrumbs.current().isEmpty)
    }
}
