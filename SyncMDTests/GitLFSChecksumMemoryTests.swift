import Darwin
import XCTest
@testable import Sync_md

/// Issue #520: hashing a downloaded LFS object must not hold the file in
/// memory. Without a pool per chunk, the 1 MB `Data` chunks stay allocated
/// until the loop ends: measured growth in `phys_footprint` was 1028 MB for a
/// 1 GiB file, against 1 MB with the pool.
final class GitLFSChecksumMemoryTests: XCTestCase {
    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    func testHashingALargeFileDoesNotGrowMemoryWithTheFileSize() throws {
        let megabytes = 256
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lfs-memory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let writer = try FileHandle(forWritingTo: url)
        let block = Data(repeating: 0x5a, count: 1024 * 1024)
        for _ in 0..<megabytes { try writer.write(contentsOf: block) }
        try writer.close()

        let lock = NSLock()
        var running = true
        let baseline = Self.footprint()
        var peak = baseline
        let sampler = Thread {
            while true {
                lock.lock(); let keepGoing = running; lock.unlock()
                if !keepGoing { break }
                let now = Self.footprint()
                lock.lock(); if now > peak { peak = now }; lock.unlock()
                usleep(2000)
            }
        }
        sampler.start()
        let result = try GitLFSPointer.sha256HexAndSize(forFileAt: url)
        lock.lock(); running = false; lock.unlock()
        usleep(20_000)

        XCTAssertEqual(result.size, Int64(megabytes) * 1024 * 1024)
        lock.lock(); let growth = peak > baseline ? peak - baseline : 0; lock.unlock()
        XCTAssertLessThan(growth, 64 * 1024 * 1024,
                          "Hashing a \(megabytes) MB file grew memory by \(growth >> 20) MB")
    }
}
