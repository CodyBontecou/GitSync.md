import Foundation
import XCTest
import Clibgit2
import libgit2
@testable import Sync_md

final class ResetBranchTests: XCTestCase {
    private var root: URL!
    private var service: LocalGitService!
    private var first = ""
    private var second = ""
    private var third = ""

    override func setUp() async throws {
        _ = git_libgit2_init()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("reset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, root.path, 0), 0)
        git_repository_free(repo)
        service = LocalGitService(localURL: root)
        first = try await commit("one\n", file: "a.md", message: "first")
        second = try await commit("two\n", file: "b.md", message: "second")
        third = try await commit("three\n", file: "a.md", message: "third")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func commit(_ content: String, file: String, message: String) async throws -> String {
        try content.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await service.stageAll()
        return try await service.commitLocal(message: message, authorName: "T", authorEmail: "t@example.com")
    }

    private func head() throws -> String {
        var repo: OpaquePointer?
        defer { git_repository_free(repo) }
        XCTAssertEqual(git_repository_open(&repo, root.path), 0)
        var oid = git_oid()
        XCTAssertEqual(git_reference_name_to_id(&oid, repo, "HEAD"), 0)
        return String(cString: git_oid_tostr_s(&oid))
    }

    private func setRemoteRef(_ sha: String) throws {
        var repo: OpaquePointer?
        defer { git_repository_free(repo) }
        XCTAssertEqual(git_repository_open(&repo, root.path), 0)
        var head: OpaquePointer?
        defer { git_reference_free(head) }
        XCTAssertEqual(git_repository_head(&head, repo), 0)
        let branch = String(cString: git_reference_shorthand(head))
        var oid = git_oid()
        XCTAssertEqual(git_oid_fromstr(&oid, sha), 0)
        var ref: OpaquePointer?
        defer { git_reference_free(ref) }
        XCTAssertEqual(git_reference_create(&ref, repo, "refs/remotes/origin/\(branch)", &oid, 1, nil), 0)
    }

    private func text(_ file: String) -> String? {
        try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
    }

    private func isStaged(_ file: String) throws -> Bool {
        var repo: OpaquePointer?
        defer { git_repository_free(repo) }
        XCTAssertEqual(git_repository_open(&repo, root.path), 0)
        var flags: UInt32 = 0
        XCTAssertEqual(git_status_file(&flags, repo, file), 0)
        return flags & (GIT_STATUS_INDEX_MODIFIED.rawValue | GIT_STATUS_INDEX_NEW.rawValue | GIT_STATUS_INDEX_DELETED.rawValue) != 0
    }

    func testSoftKeepsFilesAndStagesTheDifference() async throws {
        try await service.resetCurrentBranch(to: first, mode: .soft)
        XCTAssertEqual(try head(), first)
        XCTAssertEqual(text("a.md"), "three\n")
        XCTAssertEqual(text("b.md"), "two\n")
        XCTAssertTrue(try isStaged("b.md"))
    }

    func testMixedKeepsFilesAndUnstages() async throws {
        try await service.resetCurrentBranch(to: first, mode: .mixed)
        XCTAssertEqual(try head(), first)
        XCTAssertEqual(text("a.md"), "three\n")
        XCTAssertEqual(text("b.md"), "two\n")
        XCTAssertFalse(try isStaged("a.md"))
    }

    func testHardRestoresFilesAndDropsLocalEdits() async throws {
        try "edited\n".write(to: root.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        try await service.resetCurrentBranch(to: first, mode: .hard)
        XCTAssertEqual(try head(), first)
        XCTAssertEqual(text("a.md"), "one\n")
        XCTAssertNil(text("b.md"))
    }

    func testUnknownCommitIsRefusedAndNothingMoves() async throws {
        do {
            try await service.resetCurrentBranch(to: String(repeating: "a", count: 40), mode: .hard)
            XCTFail("Expected refusal")
        } catch {}
        XCTAssertEqual(try head(), third)
        XCTAssertEqual(text("a.md"), "three\n")
    }

    func testPreviewCountsDroppedCommitsAndNoRemote() async throws {
        let preview = try await service.resetPreview(to: first)
        XCTAssertEqual(preview.droppedCommitCount, 2)
        XCTAssertFalse(preview.dropsPushedCommits)
    }

    func testPreviewFlagsPushedCommits() async throws {
        try setRemoteRef(second)
        let dropsPushed = try await service.resetPreview(to: first)
        XCTAssertTrue(dropsPushed.dropsPushedCommits)
        // Only the unpushed third commit would go.
        let onlyLocal = try await service.resetPreview(to: second)
        XCTAssertEqual(onlyLocal.droppedCommitCount, 1)
        XCTAssertFalse(onlyLocal.dropsPushedCommits)
    }

    func testResetToRemoteMatchesTheRemoteTrackingBranch() async throws {
        try setRemoteRef(second)
        try "dirty\n".write(to: root.appendingPathComponent("b.md"), atomically: true, encoding: .utf8)
        try await service.resetToRemote()
        XCTAssertEqual(try head(), second)
        XCTAssertEqual(text("a.md"), "one\n")
        XCTAssertEqual(text("b.md"), "two\n")
    }

    func testResetToRemoteWithoutRemoteBranchFails() async throws {
        do {
            try await service.resetToRemote()
            XCTFail("Expected failure")
        } catch {}
        XCTAssertEqual(try head(), third)
    }

    func testResetRefusedWhileMergeInProgress() async throws {
        try "x".write(to: root.appendingPathComponent(".git/MERGE_HEAD"), atomically: true, encoding: .utf8)
        try? await service.resetCurrentBranch(to: first, mode: .hard)
        XCTAssertEqual(try head(), third)
    }

    func testHardResetDropsStagedNewFileButKeepsUntrackedFile() async throws {
        try "staged\n".write(to: root.appendingPathComponent("c.md"), atomically: true, encoding: .utf8)
        try await service.stage(path: "c.md")
        try "loose\n".write(to: root.appendingPathComponent("loose.md"), atomically: true, encoding: .utf8)
        try await service.resetCurrentBranch(to: third, mode: .hard)
        XCTAssertNil(text("c.md"))
        XCTAssertEqual(text("loose.md"), "loose\n")
        XCTAssertEqual(try head(), third)
    }

    func testResetToCurrentCommitDropsNothing() async throws {
        let preview = try await service.resetPreview(to: third)
        XCTAssertEqual(preview.droppedCommitCount, 0)
        try await service.resetCurrentBranch(to: third, mode: .mixed)
        XCTAssertEqual(try head(), third)
        XCTAssertEqual(text("a.md"), "three\n")
    }

    func testResetRefusedOnDetachedHead() async throws {
        var repo: OpaquePointer?
        defer { git_repository_free(repo) }
        XCTAssertEqual(git_repository_open(&repo, root.path), 0)
        var oid = git_oid()
        XCTAssertEqual(git_oid_fromstr(&oid, second), 0)
        XCTAssertEqual(git_repository_set_head_detached(repo, &oid), 0)
        do {
            try await service.resetCurrentBranch(to: first, mode: .hard)
            XCTFail("Expected refusal")
        } catch LocalGitError.detachedHead {}
        XCTAssertEqual(try head(), second)
    }
}
