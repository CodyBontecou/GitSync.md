import Foundation
import libgit2
import XCTest
@testable import Sync_md

/// Issue #520: a pull's checkout read every downloaded LFS file, including the
/// ones the update didn't touch.
final class PullCheckoutReadsTests: XCTestCase {
    private var root: URL!
    private var bare: String { root.appendingPathComponent("remote.git").path }
    private var vault: URL { root.appendingPathComponent("vault", isDirectory: true) }
    private let photo = Data(repeating: 0x41, count: 300_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pull-checkout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try publish("one\n")
        try UITestGitFixtures.clone(fromBareAtPath: bare, toWorktreeAtPath: vault.path)
        try photo.write(to: vault.appendingPathComponent("photo.bin"))
    }

    override func tearDown() {
        GitLFSCleanStatusCacheStore.forgetMemory()
        try? FileManager.default.removeItem(at: root)
    }

    private func publish(_ note: String) throws {
        let pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: photo), size: Int64(photo.count))
        _ = try UITestGitFixtures.commitToBare(atPath: bare, files: [
            ".gitattributes": Data("*.bin filter=lfs diff=lfs merge=lfs -text\n".utf8),
            "note.md": Data(note.utf8),
            "photo.bin": Data(pointer.serializedString.utf8),
        ], message: note)
    }

    private final class Reported { var paths: Set<String> = [] }

    /// libgit2 reports a file as different only after reading it, or after
    /// finding that the index entry it trusts is not the checked-out version.
    private func filesReportedByCheckout(changedPaths: Set<String>?) throws -> Set<String> {
        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_open(&repo, vault.path), 0)
        defer { git_repository_free(repo) }
        var index: OpaquePointer?
        XCTAssertEqual(git_repository_index(&index, repo), 0)
        defer { git_index_free(index) }
        if let changedPaths {
            // Entries dated after the index was written are never trusted.
            Thread.sleep(forTimeInterval: 1.1)
            try LocalGitService.matchUntouchedFilesForCheckout(index: index, root: vault, changedPaths: changedPaths)
        }
        var head: OpaquePointer?
        XCTAssertEqual(git_revparse_single(&head, repo, "HEAD"), 0)
        defer { git_object_free(head) }

        let reported = Reported()
        var options = git_checkout_options()
        git_checkout_options_init(&options, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
        options.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue
        options.notify_flags = GIT_CHECKOUT_NOTIFY_DIRTY.rawValue
        options.notify_payload = Unmanaged.passUnretained(reported).toOpaque()
        options.notify_cb = { _, path, _, _, _, payload in
            if let path, let payload {
                Unmanaged<Reported>.fromOpaque(payload).takeUnretainedValue().paths.insert(String(cString: path))
            }
            return 0
        }
        XCTAssertEqual(git_checkout_tree(repo, head, &options), 0)
        return reported.paths
    }

    func testCheckoutDoesNotReadAnUntouchedLFSFile() throws {
        XCTAssertEqual(try filesReportedByCheckout(changedPaths: nil), ["photo.bin"])
        XCTAssertEqual(try filesReportedByCheckout(changedPaths: []), [])
        XCTAssertEqual(try Data(contentsOf: vault.appendingPathComponent("photo.bin")), photo)
    }

    func testCheckoutStillComparesAFileTheUpdateChanges() throws {
        XCTAssertEqual(try filesReportedByCheckout(changedPaths: ["photo.bin"]), ["photo.bin"])
    }

    /// Git may store "é" as two characters while the changed paths use one.
    func testAChangedFileIsRecognizedInEitherUnicodeForm() throws {
        let stored = "cafe\u{301}.md"
        try Data("text\n".utf8).write(to: vault.appendingPathComponent(stored))
        var index: OpaquePointer?
        XCTAssertEqual(git_index_open(&index, root.appendingPathComponent("private-index").path), 0)
        defer { git_index_free(index) }
        try stored.withCString { path in
            var entry = git_index_entry()
            entry.path = path
            entry.mode = UInt32(GIT_FILEMODE_BLOB.rawValue)
            XCTAssertEqual(git_index_add(index, &entry), 0)
        }
        func size() -> UInt32? { git_index_get_byindex(index, 0)?.pointee.file_size }

        try LocalGitService.matchUntouchedFilesForCheckout(index: index, root: vault, changedPaths: ["caf\u{e9}.md"])
        XCTAssertEqual(size(), 0)
        try LocalGitService.matchUntouchedFilesForCheckout(index: index, root: vault, changedPaths: [])
        XCTAssertEqual(size(), 5)
    }

    /// The details given to checkout must stay out of the repository's index.
    func testAnEditMadeDuringCheckoutIsStillFoundAfterwards() async throws {
        try publish("two\n")
        let file = vault.appendingPathComponent("photo.bin")
        var edit = photo
        edit[0] ^= 1
        let git = LocalGitService(localURL: vault, pullOnlyBeforeFinalCheckout: { try? edit.write(to: file) })

        let result = try await git.executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(result.pullResult?.updated, true)
        XCTAssertEqual(try String(contentsOf: vault.appendingPathComponent("note.md"), encoding: .utf8), "two\n")
        XCTAssertEqual(try Data(contentsOf: file), edit)
        let info = try await LocalGitService(localURL: vault).repoInfo()
        XCTAssertEqual(info.changeCount, 1)
    }
}
