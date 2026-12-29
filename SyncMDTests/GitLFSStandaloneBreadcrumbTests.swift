import Foundation
import XCTest
@testable import Sync_md

/// Issue #520: `AppState.fetchLFSFile` calls `GitLFSService.hydrateWorktree`
/// directly, with no pull around it. That must never leave a pull breadcrumb,
/// or the next launch would report a pull that never happened.
final class GitLFSStandaloneBreadcrumbTests: XCTestCase {
    private enum Outcome { case success, serverError, cancelled }

    private final class Transport: GitLFSHTTPTransport, @unchecked Sendable {
        let outcome: Outcome
        let oid: String
        let object: Data
        private let lock = NSLock()
        private var seen: [[PullBreadcrumbs.Record]] = []

        init(outcome: Outcome, oid: String, object: Data) {
            self.outcome = outcome; self.oid = oid; self.object = object
        }

        var breadcrumbsSeenDuringRequests: [[PullBreadcrumbs.Record]] {
            lock.lock(); defer { lock.unlock() }; return seen
        }

        func response(for request: URLRequest, body: Data?) async throws -> (Data, HTTPURLResponse) {
            lock.lock(); seen.append(PullBreadcrumbs.current()); lock.unlock()
            func http(_ status: Int) -> HTTPURLResponse {
                HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            }
            if request.url?.path.hasSuffix("/objects/batch") == true {
                let json = """
                {"transfer":"basic","objects":[{"oid":"\(oid)","size":\(object.count),"actions":{"download":{"href":"https://lfs.example.test/objects/\(oid)"}}}]}
                """
                return (Data(json.utf8), http(200))
            }
            switch outcome {
            case .success: return (object, http(200))
            case .serverError: return (Data(), http(500))
            case .cancelled: throw CancellationError()
            }
        }
    }

    private var repoURL: URL!
    private var object: Data!
    private var pointer: GitLFSPointer!

    override func setUpWithError() throws {
        _ = PullBreadcrumbs.takeInterrupted()
        repoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lfs-standalone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try """
        [remote "origin"]
            url = https://github.com/example/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        object = Data("standalone lfs object\n".utf8)
        pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: object), size: Int64(object.count))
        try Data(pointer.serializedString.utf8).write(to: repoURL.appendingPathComponent("Manual.pdf"))
    }

    override func tearDownWithError() throws {
        _ = PullBreadcrumbs.takeInterrupted()
        try? FileManager.default.removeItem(at: repoURL)
    }

    private func hydrate(_ outcome: Outcome) async throws -> Transport {
        let transport = Transport(outcome: outcome, oid: pointer.oid, object: object)
        let service = GitLFSService(localURL: repoURL, credentials: .gitHubPAT("ghp_test"), transport: transport)
        _ = try await service.hydrateWorktree(candidatePaths: ["Manual.pdf"])
        return transport
    }

    func testDownloadingOneFileLeavesNoBreadcrumbOnSuccess() async throws {
        let transport = try await hydrate(.success)
        XCTAssertEqual(try Data(contentsOf: repoURL.appendingPathComponent("Manual.pdf")), object)
        XCTAssertTrue(PullBreadcrumbs.current().isEmpty)
        XCTAssertTrue(transport.breadcrumbsSeenDuringRequests.allSatisfy(\.isEmpty), "Nothing recorded mid-download")
    }

    func testDownloadingOneFileLeavesNoBreadcrumbOnError() async throws {
        do {
            _ = try await hydrate(.serverError)
            XCTFail("A 500 from the LFS server should throw")
        } catch {}
        XCTAssertTrue(PullBreadcrumbs.current().isEmpty)
    }

    func testDownloadingOneFileLeavesNoBreadcrumbOnCancellation() async throws {
        do {
            _ = try await hydrate(.cancelled)
            XCTFail("A cancelled download should throw")
        } catch {
            XCTAssertTrue(error.isCancellation, "\(error)")
        }
        XCTAssertTrue(PullBreadcrumbs.current().isEmpty)
    }

    func testLFSStagesAdvanceAnExistingPullBreadcrumbWithoutEndingIt() async throws {
        PullBreadcrumbs.stage("fast-forward", repositoryPath: repoURL.path)
        let transport = try await hydrate(.success)

        XCTAssertEqual(transport.breadcrumbsSeenDuringRequests.last?.map(\.stage), ["LFS download"])
        XCTAssertEqual(PullBreadcrumbs.current().map(\.stage), ["LFS checkout"],
                       "The pull that owns the breadcrumb ends it, not the LFS service")
    }
}
