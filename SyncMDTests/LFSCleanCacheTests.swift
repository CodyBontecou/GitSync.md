import Foundation
import libgit2
import XCTest
@testable import Sync_md

/// Issue #520: a scan reads a downloaded LFS file in full once, then only
/// again when the file may have changed.
final class LFSCleanCacheTests: XCTestCase {
    private var root: URL!
    private var vault: URL { root.appendingPathComponent("vault", isDirectory: true) }
    private var file: URL { vault.appendingPathComponent("photo.bin") }
    private let content = Data(repeating: 0x41, count: 3 * 1024 * 1024)
    private var sameSizeEdit: Data { Data(repeating: 0x42, count: content.count) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lfs-clean-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: content), size: Int64(content.count))
        let bare = root.appendingPathComponent("remote.git").path
        _ = try UITestGitFixtures.commitToBare(atPath: bare, files: [
            ".gitattributes": Data("*.bin filter=lfs diff=lfs merge=lfs -text\n".utf8),
            "photo.bin": Data(pointer.serializedString.utf8),
        ], message: "Base")
        try UITestGitFixtures.clone(fromBareAtPath: bare, toWorktreeAtPath: vault.path)
        try content.write(to: file)
    }

    override func tearDown() {
        GitLFSCleanStatusCacheStore.forgetMemory()
        try? FileManager.default.removeItem(at: root)
    }

    /// Whether the file is reported clean, and whether its bytes were read.
    private func check(cancelAfter limit: Int = .max) throws -> (clean: Bool, read: Bool) {
        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_open(&repo, vault.path), 0)
        defer { git_repository_free(repo) }
        var index: OpaquePointer?
        XCTAssertEqual(git_repository_index(&index, repo), 0)
        defer { git_index_free(index) }
        var chunks = 0
        let clean = GitLFSService.isCleanHydratedLFSFile(
            repo: repo, index: index, repositoryURL: vault, path: "photo.bin",
            statusFlags: GIT_STATUS_WT_MODIFIED.rawValue,
            isCancelled: { chunks += 1; return chunks > limit }
        )
        return (clean, chunks > 0)
    }

    private func settle() {
        Thread.sleep(forTimeInterval: GitLFSCleanStatusCacheStore.settleTime + 0.1)
    }

    private func setModified(_ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    private func assertChecks(_ result: (clean: Bool, read: Bool), clean: Bool, read: Bool, line: UInt = #line) {
        XCTAssertEqual(result.clean, clean, "clean", line: line)
        XCTAssertEqual(result.read, read, "read", line: line)
    }

    func testAnUntouchedFileIsReadOnceEvenAcrossLaunches() throws {
        settle()
        assertChecks(try check(), clean: true, read: true)
        assertChecks(try check(), clean: true, read: false)
        GitLFSCleanStatusCacheStore.save(repositoryURL: vault)
        GitLFSCleanStatusCacheStore.forgetMemory()
        assertChecks(try check(), clean: true, read: false)
    }

    func testASameSizeEditWithTheOldDateIsFound() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try setModified(date)
        settle()
        _ = try check()
        assertChecks(try check(), clean: true, read: false)

        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: sameSizeEdit)
        try handle.close()
        try setModified(date)

        assertChecks(try check(), clean: false, read: true)
    }

    func testAReplacedFileWithTheOldSizeAndDateIsFound() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try setModified(date)
        settle()
        _ = try check()
        try sameSizeEdit.write(to: file, options: .atomic)
        try setModified(date)
        assertChecks(try check(), clean: false, read: true)
    }

    func testAFileChangedMomentsAgoIsReadAgain() throws {
        try content.write(to: file)
        assertChecks(try check(), clean: true, read: true)
        assertChecks(try check(), clean: true, read: true)
    }

    func testAStoppedCheckIsNotRemembered() throws {
        settle()
        assertChecks(try check(cancelAfter: 1), clean: false, read: true)
        assertChecks(try check(), clean: true, read: true)
    }

    func testAFileOfAnotherSizeIsNotRead() throws {
        try Data(repeating: 0x41, count: 100).write(to: file)
        assertChecks(try check(), clean: false, read: false)
    }

    func testACacheFromAnOlderVersionIsIgnored() throws {
        settle()
        let folder = vault.appendingPathComponent(".git/syncmd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = #"{"entries":{"photo.bin":{"pointerOID":"\#(GitLFSPointer.sha256Hex(for: content))","pointerSize":\#(content.count),"fileSize":\#(content.count),"modificationTime":1}}}"#
        try Data(old.utf8).write(to: folder.appendingPathComponent("lfs-clean-cache.json"))
        try sameSizeEdit.write(to: file)
        assertChecks(try check(), clean: false, read: true)
    }
}
