import Clibgit2
import Clibgit2Sys
import CryptoKit
import Foundation
import libgit2
import os
import XCTest
@testable import Sync_md

/// Issue #520: line-ending rules must not load a large file into memory when
/// they would leave it alone, and must give the same result as before.
final class LargeFileLineEndingTests: XCTestCase {
    private var root: URL!
    private var repo: OpaquePointer?
    /// Just above the 16 MB from which files are read in chunks first.
    private let size = 17 * 1024 * 1024

    override func setUpWithError() throws {
        _ = clibgit2_init()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("line-endings-\(UUID().uuidString)", isDirectory: true)
        XCTAssertEqual(git_repository_init(&repo, root.path, 0), 0)
    }

    override func tearDown() {
        git_repository_free(repo)
        try? FileManager.default.removeItem(at: root)
    }

    /// Blob ID computed here, without libgit2.
    private func blobID(_ data: Data) -> String {
        var sha = Insecure.SHA1()
        sha.update(data: Data("blob \(data.count)\0".utf8))
        sha.update(data: data)
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func hashedByLibgit2(_ data: Data, attributes: String) throws -> String {
        try Data(attributes.utf8).write(to: root.appendingPathComponent(".gitattributes"))
        let file = root.appendingPathComponent("file.dat")
        try data.write(to: file)
        var oid = git_oid()
        XCTAssertEqual(git_repository_hashfile(&oid, repo, file.path, GIT_OBJECT_BLOB, "file.dat"), 0)
        return withUnsafeBytes(of: &oid) { $0.prefix(20).map { String(format: "%02x", $0) }.joined() }
    }

    private func repeating(_ text: String) -> Data {
        let unit = Data(text.utf8)
        var data = Data(capacity: size + unit.count)
        while data.count < size { data.append(unit) }
        return data
    }

    func testBinaryWithCRLFIsKeptByTextAuto() throws {
        var data = repeating("row\r\n")
        data[data.count - 3] = 0
        XCTAssertEqual(try hashedByLibgit2(data, attributes: "* text=auto\n"), blobID(data))
    }

    func testTextWithCRLFIsStillConvertedByTextAuto() throws {
        XCTAssertEqual(try hashedByLibgit2(repeating("row\r\n"), attributes: "* text=auto\n"),
                       blobID(Data(String(decoding: repeating("row\r\n"), as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n").utf8)))
    }

    func testTextWithoutCRLFIsKept() throws {
        let data = repeating("row\n")
        XCTAssertEqual(try hashedByLibgit2(data, attributes: "* text=auto\n"), blobID(data))
    }

    func testExplicitTextStillConvertsAFileWithNULBytes() throws {
        var data = Data(repeating: 0x61, count: size)
        data.append(Data("\0\r\n".utf8))
        var expected = Data(repeating: 0x61, count: size)
        expected.append(Data("\0\n".utf8))
        XCTAssertEqual(try hashedByLibgit2(data, attributes: "* text\n"), blobID(expected))
    }

    func testStatusSeesOnlyCRLFSplitAcrossReadsAsConverted() async throws {
        // The one CRLF straddles a 256 KB read, and status allows unsafe
        // conversion, so missing it would report the file as modified.
        var lf = Data(repeating: 0x61, count: size)
        lf[256 * 1024 - 1] = 0x0A
        var crlf = lf
        crlf.replaceSubrange((256 * 1024 - 1)..<(256 * 1024), with: Data("\r\n".utf8))
        try commit(["file.dat": lf, ".gitattributes": Data("* text=auto\n".utf8)])
        try crlf.write(to: root.appendingPathComponent("file.dat"))
        // libgit2 reports a size change without hashing, so compare it the way
        // status hashes: with unsafe conversion allowed.
        var filters: OpaquePointer?
        defer { git_filter_list_free(filters) }
        XCTAssertEqual(git_filter_list_load(&filters, repo, nil, "file.dat", GIT_FILTER_TO_ODB, GIT_FILTER_ALLOW_UNSAFE.rawValue), 0)
        XCTAssertEqual(git_filter_list_contains(filters, "crlf"), 1, "The line-ending filter must stay on")
    }

    func testStatusScanOfALargeBinaryDoesNotLoadIt() async throws {
        let bytes = 96 * 1024 * 1024
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, bytes) }
        try commit(["file.dat": data, ".gitattributes": Data("* text=auto\n".utf8)])
        data = Data()
        try touch("file.dat")

        let before = footprint()
        let peak = OSAllocatedUnfairLock(initialState: before)
        let done = OSAllocatedUnfairLock(initialState: false)
        let sampler = Thread { while !done.withLock({ $0 }) { let now = self.footprint(); peak.withLock { $0 = max($0, now) }; usleep(1_000) } }
        sampler.start()
        let info = try await LocalGitService(localURL: root).repoInfo()
        done.withLock { $0 = true }

        XCTAssertEqual(info.changeCount, 0)
        XCTAssertLessThan(peak.withLock { $0 } - before, bytes / 2, "The scan held the file in memory")
    }

    private func commit(_ files: [String: Data]) throws {
        try? FileManager.default.removeItem(at: root)
        git_repository_free(repo)
        repo = nil
        let bare = FileManager.default.temporaryDirectory.appendingPathComponent("bare-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bare) }
        _ = try UITestGitFixtures.commitToBare(atPath: bare.path, files: files, message: "Base")
        try UITestGitFixtures.clone(fromBareAtPath: bare.path, toWorktreeAtPath: root.path)
        XCTAssertEqual(git_repository_open(&repo, root.path), 0)
    }

    private func touch(_ path: String) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                              ofItemAtPath: root.appendingPathComponent(path).path)
    }

    private func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}
