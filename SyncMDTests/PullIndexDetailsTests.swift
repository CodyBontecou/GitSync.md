import Foundation
import libgit2
import XCTest
@testable import Sync_md

/// Issue #520: a pull rebuilt the Git index without the size and dates of the
/// files, so every scan after it read the whole vault again.
final class PullIndexDetailsTests: XCTestCase {
    private var root: URL!
    private var bare: String { root.appendingPathComponent("remote.git").path }
    private var vault: URL { root.appendingPathComponent("vault", isDirectory: true) }
    private let photo = Data(repeating: 0x41, count: 300_000)
    private var pointer: GitLFSPointer { .init(oid: GitLFSPointer.sha256Hex(for: photo), size: Int64(photo.count)) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pull-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try publish("one\n")
        try UITestGitFixtures.clone(fromBareAtPath: bare, toWorktreeAtPath: vault.path)
        try photo.write(to: vault.appendingPathComponent("photo.bin"))
        try publish("two\n")
    }

    override func tearDown() {
        GitLFSCleanStatusCacheStore.forgetMemory()
        try? FileManager.default.removeItem(at: root)
    }

    private func publish(_ note: String) throws {
        _ = try UITestGitFixtures.commitToBare(atPath: bare, files: [
            ".gitattributes": Data("*.bin filter=lfs diff=lfs merge=lfs -text\n".utf8),
            "changes.md": Data(note.utf8),
            "same.md": Data("unchanged\n".utf8),
            "photo.bin": Data(pointer.serializedString.utf8),
        ], message: note)
    }

    private func withIndex(_ body: (OpaquePointer) throws -> Void) throws {
        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_open(&repo, vault.path), 0)
        defer { git_repository_free(repo) }
        var index: OpaquePointer?
        XCTAssertEqual(git_repository_index(&index, repo), 0)
        defer { git_index_free(index) }
        try body(XCTUnwrap(index))
    }

    private func recorded(_ path: String) throws -> (size: Int, modified: Int) {
        var result = (size: -1, modified: -1)
        try withIndex { index in
            let entry = try XCTUnwrap(git_index_get_bypath(index, path, 0))
            result = (Int(entry.pointee.file_size), Int(entry.pointee.mtime.seconds))
        }
        return result
    }

    private func modified(_ path: String) throws -> Int {
        var info = stat()
        XCTAssertEqual(lstat(vault.appendingPathComponent(path).path, &info), 0)
        return info.st_mtimespec.tv_sec
    }

    /// The state earlier versions left every pulled vault in.
    private func forgetDetails() throws {
        try withIndex { index in
            for position in 0..<git_index_entrycount(index) {
                var entry = try XCTUnwrap(git_index_get_byindex(index, position)).pointee
                entry.file_size = 0
                entry.mtime = git_index_time()
                entry.ctime = git_index_time()
                XCTAssertEqual(git_index_add(index, &entry), 0)
            }
            XCTAssertEqual(git_index_write(index), 0)
        }
    }

    private func pull() async throws -> Bool? {
        try await LocalGitService(localURL: vault).executePullOnly(pat: "", expectedBranch: "main").pullResult?.updated
    }

    private func assertDetailsRecorded(line: UInt = #line) async throws {
        let same = try recorded("same.md")
        XCTAssertEqual(same.size, 10, line: line)
        XCTAssertEqual(same.modified, try modified("same.md"), line: line)
        XCTAssertEqual(try recorded("photo.bin").size, pointer.serializedString.utf8.count, line: line)
        let info = try await LocalGitService(localURL: vault).repoInfo()
        XCTAssertEqual(info.changeCount, 0, line: line)
        XCTAssertEqual(try Data(contentsOf: vault.appendingPathComponent("photo.bin")), photo, line: line)
    }

    func testAPullKeepsTheDetailsOfUnchangedFiles() async throws {
        let updated = try await pull()
        XCTAssertEqual(updated, true)
        XCTAssertEqual(try String(contentsOf: vault.appendingPathComponent("changes.md"), encoding: .utf8), "two\n")
        try await assertDetailsRecorded()
    }

    func testAPullRepairsAVaultThatLostThem() async throws {
        try forgetDetails()
        XCTAssertEqual(try recorded("same.md").size, 0)
        let updated = try await pull()
        XCTAssertEqual(updated, true)
        try await assertDetailsRecorded()
    }

    func testASameSizeEditWithTheOldDateStillBlocksTheNextPull() async throws {
        for path in ["same.md", "photo.bin"] {
            _ = try await pull()
            let file = vault.appendingPathComponent(path)
            let original = try Data(contentsOf: file)
            let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
            var edit = original
            edit[0] ^= 1
            try edit.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            try publish("after \(path)\n")

            let result = try await LocalGitService(localURL: vault).executePullOnly(pat: "", expectedBranch: "main")
            XCTAssertNotEqual(result.pullResult?.updated, true, path)
            XCTAssertEqual(try Data(contentsOf: file), edit, path)
            try original.write(to: file)
        }
    }
}
