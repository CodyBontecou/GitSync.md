import Clibgit2
import Network
import XCTest
import libgit2
@testable import Sync_md

/// Saved credentials and pushes stay with the server of the saved repository
/// address, whatever the working copy's Git configuration says.
final class GitCredentialScopeTests: XCTestCase {
    private var root: URL!
    private var service: LocalGitService!
    private var saved: GitHTTPProbe!
    private var other: GitHTTPProbe!

    override func setUp() async throws {
        _ = git_libgit2_init()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("scope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        saved = try await GitHTTPProbe.start()
        other = try await GitHTTPProbe.start()
        var repo: OpaquePointer?
        defer { git_repository_free(repo) }
        XCTAssertEqual(git_repository_init(&repo, root.path, 0), 0)
        var remote: OpaquePointer?
        defer { git_remote_free(remote) }
        XCTAssertEqual(git_remote_create(&remote, repo, "origin", saved.url), 0)
        service = LocalGitService(localURL: root)
        try "one\n".write(to: root.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        try await service.stageAll()
        _ = try await service.commitLocal(message: "first", authorName: "T", authorEmail: "t@example.com")
    }

    override func tearDown() async throws {
        saved.stop()
        other.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func configure(url: String? = nil, pushURL: String? = nil) throws {
        var repo: OpaquePointer?
        defer { git_repository_free(repo) }
        XCTAssertEqual(git_repository_open(&repo, root.path), 0)
        if let url { XCTAssertEqual(git_remote_set_url(repo, "origin", url), 0) }
        if let pushURL { XCTAssertEqual(git_remote_set_pushurl(repo, "origin", pushURL), 0) }
    }

    private func payload(approving endpoint: String? = nil) -> String {
        var credentials = GitRemoteCredentials.httpsToken(username: "user", password: "dummy").scoped(to: saved.url)
        credentials.approvedPushEndpoint = endpoint
        return credentials.transportPayload
    }

    private func assertNotApproved(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected the operation to stop", file: file, line: line)
        } catch LocalGitError.remoteServerNotApproved(_) {
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    // MARK: Transport

    func testEveryPushPathStopsAtASeparatePushServer() async throws {
        try configure(pushURL: other.url)
        let service = service!, payload = payload()
        _ = try await service.createTag(name: "v1", targetOID: nil, message: nil, authorName: "T", authorEmail: "t@example.com")

        await assertNotApproved { try await service.pushCurrentBranch(pat: payload) }
        await assertNotApproved { try await service.pushTag(name: "v1", pat: payload) }
        await assertNotApproved { try await service.pushHeadToNewBranch(name: "side", pat: payload) }
        try "two\n".write(to: root.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        try await service.stageAll()
        await assertNotApproved {
            _ = try await service.commitAndPush(message: "m", authorName: "T", authorEmail: "t@example.com", pat: payload)
        }
        // A public repository sends no credentials, but its commits stay too.
        let publicPayload = GitRemoteCredentials.none.scoped(to: saved.url).transportPayload
        await assertNotApproved { try await service.pushCurrentBranch(pat: publicPayload) }

        XCTAssertEqual(other.requests.count, 0)
    }

    func testGitHubTokenIsNeverSentToAnotherServer() async throws {
        try configure(pushURL: other.url)
        // A bare token, with no saved address, as older call sites pass it.
        do {
            try await service.pushCurrentBranch(pat: "dummy")
            XCTFail("Expected the push to stop")
        } catch {}
        var scoped = GitRemoteCredentials.gitHubPAT("dummy").scoped(to: "https://github.com/owner/notes")
        scoped.approvedPushEndpoint = GitRemoteEndpoint(other.url)?.description
        do {
            try await service.pushCurrentBranch(pat: scoped.transportPayload)
            XCTFail("Expected the push to stop")
        } catch LocalGitError.gitHubTokenNotAllowed(_) {
        } catch { XCTFail("Unexpected error: \(error)") }

        XCTAssertGreaterThan(other.requests.count, 0, "The server must have asked for credentials")
        XCTAssertEqual(other.authorizations, [])
    }

    func testFetchRefusesCredentialsAfterOriginChanged() async throws {
        try configure(url: other.url)
        let service = service!, payload = payload()
        await assertNotApproved { try await service.fetchRemote(pat: payload) }
        await assertNotApproved { _ = try await service.pullPlan(pat: payload) }
        XCTAssertGreaterThan(other.requests.count, 0, "The server must have asked for credentials")
        XCTAssertEqual(other.authorizations, [])
    }

    func testMatchingServerStillAuthenticates() async throws {
        try? await service.fetchRemote(pat: payload())
        XCTAssertEqual(saved.authorizations, [GitHTTPProbe.expectedAuthorization])
        try? await service.pushCurrentBranch(pat: payload())
        XCTAssertEqual(saved.authorizations.count, 2)
        _ = try? await LocalGitService.checkRemoteConnection(
            remoteURL: saved.url, pat: GitRemoteCredentials.httpsToken(username: "user", password: "dummy").transportPayload
        )
        XCTAssertEqual(saved.authorizations.count, 3)
    }

    func testApprovedPushServerAuthenticatesForPushOnly() async throws {
        let endpoint = try XCTUnwrap(GitRemoteEndpoint(other.url)?.description)
        try configure(pushURL: other.url)
        try? await service.pushCurrentBranch(pat: payload(approving: endpoint))
        XCTAssertEqual(other.authorizations, [GitHTTPProbe.expectedAuthorization])

        try configure(url: other.url)
        let service = service!, payload = payload(approving: endpoint)
        await assertNotApproved { try await service.fetchRemote(pat: payload) }
        XCTAssertEqual(other.authorizations.count, 1)
    }

    func testRedirectsKeepCredentialsOnTheSavedHost() async throws {
        saved.redirect = other.url.replacingOccurrences(of: "127.0.0.1", with: "localhost")
        try? await service.fetchRemote(pat: payload())
        XCTAssertEqual(other.requests.count, 0)

        // A renamed repository redirects within its own server.
        saved.redirect = "http://127.0.0.1:\(saved.port)/renamed.git"
        try? await service.fetchRemote(pat: payload())
        XCTAssertEqual(saved.authorizations, [GitHTTPProbe.expectedAuthorization])
    }

    func testLFSRefusesCredentialsAfterOriginChanged() async throws {
        try configure(url: other.url)
        let pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: Data("x".utf8)), size: 1)
        try pointer.serializedString.write(to: root.appendingPathComponent("b.bin"), atomically: true, encoding: .utf8)
        try "*.bin filter=lfs diff=lfs merge=lfs -text\n".write(
            to: root.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        try await service.stageAll()
        let service = service!, payload = payload()
        await assertNotApproved { _ = try await service.hydrateLFSObjects(pat: payload) }
        XCTAssertEqual(other.requests.count, 0)
    }

    // MARK: Endpoints

    func testEndpointsNormalizeEquivalentAddresses() {
        XCTAssertEqual(GitRemoteEndpoint("https://GitHub.com/o/r.git"), .gitHub)
        XCTAssertEqual(GitRemoteEndpoint("https://user:p%40ss@github.com:443/o/r"), .gitHub)
        for address in ["git@host.example:o/r.git", "host.example:o/r", "ssh://git@host.example/o/r.git",
                        "ssh://host.example:22/o/r", "git+ssh://host.example/o/r", "[git@host.example:22]:o/r"] {
            XCTAssertEqual(GitRemoteEndpoint(address)?.description, "ssh://host.example:22", address)
        }
        XCTAssertEqual(GitRemoteEndpoint("[git@host.example:2222]:o/r"), GitRemoteEndpoint("ssh://host.example:2222/o/r"))
        XCTAssertEqual(GitRemoteEndpoint("git@[::1]:o/r"), GitRemoteEndpoint("ssh://[::1]/o/r"))
        XCTAssertEqual(GitRemoteEndpoint("/srv/notes.git"), GitRemoteEndpoint("file:///other.git"))
    }

    func testEndpointsDifferBySchemeHostOrPortAndRejectAmbiguousAddresses() {
        for address in ["http://github.com/o/r", "https://github.com:8443/o/r", "https://github.com.example/o/r",
                        "ssh://github.com/o/r", "git@github.com:o/r", "https://github.com@host.example/o/r"] {
            let endpoint = GitRemoteEndpoint(address)
            XCTAssertNotNil(endpoint, address)
            XCTAssertNotEqual(endpoint, .gitHub, address)
        }
        for address in ["", "https:///o/r", "https://github.com?@host.example/o/r", "https://github.com#@host.example/o/r",
                        "https://github.com\\@host.example/o/r", "https://a@github.com@host.example/o/r",
                        "https://github.com:99999/o/r", "https://github.com:4x/o/r", "https://git%68ub.com/o/r",
                        "https://github.com\n.host.example/o/r", "-oProxy:x"] {
            XCTAssertNil(GitRemoteEndpoint(address), address)
        }
    }

    func testCredentialScopeUsesTheSavedAddress() {
        let token = GitRemoteCredentials.gitHubPAT("dummy")
        XCTAssertTrue(token.scoped(to: "owner/notes").mayAuthenticate(to: "https://github.com/owner/notes.git"))
        XCTAssertFalse(token.scoped(to: "https://git.example/o/r").mayAuthenticate(to: "https://git.example/o/r"))
        XCTAssertFalse(token.scoped(to: "https://git.example/o/r").mayAuthenticate(to: "https://github.com/o/r"))

        let key = GitRemoteCredentials.sshKey(username: "git", privateKey: "dummy")
        XCTAssertFalse(key.mayAuthenticate(to: "git@host.example:o/r"), "No saved address")
        XCTAssertFalse(key.scoped(to: "").mayAuthenticate(to: "git@host.example:o/r"))
        XCTAssertTrue(key.scoped(to: "git@host.example:o/r").mayAuthenticate(to: "ssh://git@host.example/o/r"))
        XCTAssertFalse(key.scoped(to: "git@host.example:o/r").mayAuthenticate(to: "ssh://git@host.example:2222/o/r"))
    }

    func testApprovedSSHPushServerIsForPushesOnly() {
        var key = GitRemoteCredentials.sshKey(username: "git", privateKey: "dummy").scoped(to: "git@host.example:o/r")
        XCTAssertFalse(key.mayPush(to: "git@push.example:o/r"))

        key.approvedPushEndpoint = GitRemoteEndpoint("git@push.example:o/r")?.description
        XCTAssertTrue(key.mayPush(to: "ssh://git@push.example/o/r"))
        XCTAssertTrue(key.mayAuthenticate(to: "ssh://git@push.example/o/r", forPush: true))
        XCTAssertFalse(key.mayAuthenticate(to: "ssh://git@push.example/o/r"))
        XCTAssertFalse(key.mayPush(to: "ssh://git@push.example:2222/o/r"))
    }

    // MARK: App state

    @MainActor
    func testAppStateScopesCredentialsAndReportsSeparatePushServerWhenAdding() async throws {
        try configure(pushURL: "https://user:secret@push.example/o/r.git")
        let reposFile = FileManager.default.temporaryDirectory.appendingPathComponent("repos-scope-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: reposFile) }
        let state = AppState(reposFileURL: reposFile, loadPersistedState: false)

        await state.addLocalRepo(url: root, bookmarkData: try root.bookmarkData(), authorName: "T", authorEmail: "t@example.com")

        let repo = try XCTUnwrap(state.repos.first)
        XCTAssertEqual(repo.repoURL, saved.url)
        let message = try XCTUnwrap(state.lastError)
        XCTAssertTrue(message.contains("https://push.example/o/r.git"), message)
        XCTAssertFalse(message.contains("secret"))

        defer { GitPushServerApprovalStore.shared.revoke(repoID: repo.id) }
        XCTAssertEqual(state.remoteCredentials(for: repo).savedRemoteURL, saved.url)
        XCTAssertFalse(state.remoteCredentials(for: repo).mayPush(to: "https://push.example/o/r.git"))
        GitPushServerApprovalStore.shared.approve(try XCTUnwrap(GitRemoteEndpoint("https://push.example/o/r.git")), repoID: repo.id)
        XCTAssertTrue(state.remoteCredentials(for: repo).mayPush(to: "https://push.example/o/r.git"))
    }
}

/// A loopback server that asks for Basic credentials on every request and
/// records what it receives.
private final class GitHTTPProbe: @unchecked Sendable {
    static let expectedAuthorization = "Basic " + Data("user:dummy".utf8).base64EncodedString()

    private let listener: NWListener
    private let queue = DispatchQueue(label: "GitHTTPProbe")
    private var received: [String] = []
    private var redirectTarget: String?

    private(set) var port: UInt16 = 0
    var url: String { "http://127.0.0.1:\(port)/notes.git" }
    var requests: [String] { queue.sync { received } }
    var authorizations: [String] {
        requests.flatMap { $0.components(separatedBy: "\r\n") }
            .filter { $0.lowercased().hasPrefix("authorization:") }
            .map { $0.dropFirst("authorization:".count).trimmingCharacters(in: .whitespaces) }
    }
    /// Repository address that requests for `/notes.git` are redirected to.
    var redirect: String? {
        get { queue.sync { redirectTarget } }
        set { queue.sync { redirectTarget = newValue } }
    }

    private init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    static func start() async throws -> GitHTTPProbe {
        let probe = try GitHTTPProbe()
        probe.listener.newConnectionHandler = { [weak probe] in probe?.accept($0) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            probe.listener.stateUpdateHandler = { [weak probe] state in
                switch state {
                case .ready: continuation.resume()
                case .failed(let error): continuation.resume(throwing: error)
                default: return
                }
                probe?.listener.stateUpdateHandler = nil
            }
            probe.listener.start(queue: probe.queue)
        }
        probe.port = probe.listener.port?.rawValue ?? 0
        return probe
    }

    func stop() { listener.cancel() }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self, error == nil else { return connection.cancel() }
            let buffer = buffer + (data ?? Data())
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                return done ? connection.cancel() : self.read(connection, buffer: buffer)
            }
            let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            self.received.append(head)
            let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let status: String
            if let target = self.redirectTarget, path.hasPrefix("/notes.git") {
                status = "301 Moved Permanently\r\nLocation: \(target)\(path.dropFirst("/notes.git".count))"
            } else {
                status = "401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"test\""
            }
            let response = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
