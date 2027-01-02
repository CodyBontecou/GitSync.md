import Foundation
import XCTest
import SwiftUI
import UIKit
import CryptoKit
import NIOSSH
import Clibgit2
import libgit2
@testable import Sync_md

/// Per-session fixture: exercises Foundation's real data/upload error bridge
/// without registering a global URLProtocol or requiring device networking.
private final class LFSCancellationURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "qa-lfs.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        switch url.path {
        case "/cancel":
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
        case "/offline":
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        default:
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("synthetic-lfs-response".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

final class SyncMDTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = git_libgit2_init()
    }

    func testLFSHTTPDownloadNormalizesURLSessionCancellation() async {
        await assertLFSHTTPTransportCancellation(body: nil)
    }

    func testLFSHTTPUploadNormalizesURLSessionCancellation() async {
        await assertLFSHTTPTransportCancellation(body: Data("synthetic batch".utf8))
    }

    private func assertLFSHTTPTransportCancellation(body: Data?) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LFSCancellationURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://qa-lfs.invalid/cancel")!)
        request.httpMethod = body == nil ? "GET" : "POST"
        do {
            _ = try await session.response(for: request, body: body)
            XCTFail("Transport must propagate cancellation, not return success")
        } catch is CancellationError {
            // The post-update native pull boundary recognizes this type and
            // preserves the new SHA with interruption rather than failure.
        } catch {
            XCTFail("Expected CancellationError, received \(error)")
        }
    }

    func testLFSHTTPTransportPreservesOfflineErrors() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LFSCancellationURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for body in [Data?.none, Data("synthetic batch".utf8)] {
            var request = URLRequest(url: URL(string: "https://qa-lfs.invalid/offline")!)
            request.httpMethod = body == nil ? "GET" : "POST"
            do {
                _ = try await session.response(for: request, body: body)
                XCTFail("Offline must not become success")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .notConnectedToInternet)
            } catch {
                XCTFail("Offline must retain its error rather than become cancellation: \(error)")
            }
        }
    }

    func testLFSHTTPTransportPreservesSuccessfulResponses() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LFSCancellationURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for body in [Data?.none, Data("synthetic batch".utf8)] {
            var request = URLRequest(url: URL(string: "https://qa-lfs.invalid/success")!)
            request.httpMethod = body == nil ? "GET" : "POST"
            let (data, response) = try await session.response(for: request, body: body)
            XCTAssertEqual(response.statusCode, 200)
            XCTAssertEqual(data, Data("synthetic-lfs-response".utf8))
        }
    }

    func testTagNamesRejectControlsBeforeNativeMutation() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TagControls-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, url.path, 0), 0)
        git_repository_free(repo)
        let service = LocalGitService(localURL: url)
        try "base".write(to: url.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        _ = try await service.commitLocal(message: "base", authorName: "QA", authorEmail: "qa@example.invalid")
        for message in [String?.none, "Annotation"] {
            do {
                _ = try await service.createTag(name: "release\u{0}hidden", targetOID: nil, message: message, authorName: "QA", authorEmail: "qa@example.invalid")
                XCTFail("NUL must not create a truncated tag")
            } catch {}
            let tags = try await service.listTags()
            XCTAssertTrue(tags.isEmpty)
            for tag in tags { try await service.deleteTag(name: tag.shortName) }
        }
    }

    func testTagNameValidationSupportsUnicodeAndRejectsMalformedRefs() {
        for raw in ["v1.0", "إصدار/🌱", "release/2026", " v1.0 "] {
            XCTAssertNil(GitTagName.validationMessage(raw), raw)
        }
        for raw in ["", " ", "bad..tag", "a b", "a.lock", "a@{b", "a\\b", "a/", "\tvalid", "valid\n"] {
            XCTAssertNotNil(GitTagName.validationMessage(raw), raw)
        }
        for value in Array(0..<32) + [127] {
            XCTAssertNotNil(GitTagName.validationMessage("v" + String(UnicodeScalar(value)!) + "1"))
        }
    }

    @MainActor
    func testObsidianConnectWaitsForUserConfirmation() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let url = URL(string: "syncmd://obsidian/connect?repoID=\(fixture.repoConfig.id.uuidString)&vault=Notes&requestID=\(UUID().uuidString)")!
        state.handleObsidianConnection(url)
        XCTAssertEqual(state.pendingObsidianConnection?.url, url)
        state.declinePendingObsidianConnection()
        XCTAssertNil(state.pendingObsidianConnection)
        state.approvePendingObsidianConnection()
        XCTAssertNil(state.pendingObsidianConnection)
    }

    @MainActor
    func testAppStateRejectsTagControlsBeforeDelegation() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        for scalar in [0, 9, 10, 13, 127] {
            let raw = "release" + String(UnicodeScalar(scalar)!) + "hidden"
            let result = await state.createTag(repoID: fixture.repoConfig.id, name: raw)
            XCTAssertFalse(result)
        }
        XCTAssertTrue(fixture.repository.createdTags.isEmpty)
    }

    @MainActor
    func testStashActionsFollowDisplayedIdentityAfterExternalInsertion() async throws {
        for action in ["apply", "pop", "drop"] {
            let fixture = try GitFixtureFactory.make(state: .clean)
            defer { fixture.cleanup() }
            let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
            state.repos = [fixture.repoConfig]
            state.stashesByRepo[fixture.repoConfig.id] = [GitStashEntry(index: 0, oid: "selected", message: "Selected")]
            fixture.repository.stashEntriesResult = [
                GitStashEntry(index: 0, oid: "new", message: "New"),
                GitStashEntry(index: 1, oid: "selected", message: "Selected")]
            switch action {
            case "apply": await state.applyStash(repoID: fixture.repoConfig.id, index: 0)
            case "pop": await state.popStash(repoID: fixture.repoConfig.id, index: 0)
            default: await state.dropStash(repoID: fixture.repoConfig.id, index: 0)
            }
            let indices = fixture.repository.appliedStashIndices + fixture.repository.poppedStashIndices + fixture.repository.droppedStashIndices
            XCTAssertEqual(indices, [1], action)
        }
    }

    @MainActor
    func testMissingDisplayedStashCannotMutateReplacement() async throws {
        for action in ["apply", "pop", "drop"] {
            let fixture = try GitFixtureFactory.make(state: .clean)
            defer { fixture.cleanup() }
            let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
            state.repos = [fixture.repoConfig]
            state.stashesByRepo[fixture.repoConfig.id] = [GitStashEntry(index: 0, oid: "removed", message: "Removed")]
            fixture.repository.stashEntriesResult = [GitStashEntry(index: 0, oid: "replacement", message: "Replacement")]
            switch action {
            case "apply": await state.applyStash(repoID: fixture.repoConfig.id, index: 0)
            case "pop": await state.popStash(repoID: fixture.repoConfig.id, index: 0)
            default: await state.dropStash(repoID: fixture.repoConfig.id, index: 0)
            }
            XCTAssertTrue(state.showError, action)
            XCTAssertTrue(fixture.repository.appliedStashIndices.isEmpty, action)
            XCTAssertTrue(fixture.repository.poppedStashIndices.isEmpty, action)
            XCTAssertTrue(fixture.repository.droppedStashIndices.isEmpty, action)
        }
    }

    @MainActor
    func testCallbackRoutingAcceptsCaseInsensitiveSchemeAndHost() throws {
        let state = AppState(loadPersistedState: false)
        let handler = CallbackURLHandler(appState: state)
        for value in ["syncmd://x-callback-url/status", "SYNCMD://X-CALLBACK-URL/status", "SyncMd://X-Callback-Url/status"] {
            XCTAssertTrue(handler.canHandle(try XCTUnwrap(URL(string: value))), value)
        }
        for value in ["https://x-callback-url/status", "syncmd://x-callback-url.evil/status", "syncmd://other/status"] {
            XCTAssertFalse(handler.canHandle(try XCTUnwrap(URL(string: value))), value)
        }
    }

    @MainActor
    func testCallbackRejectsAmbiguousVaultNameBeforeNavigationOrWork() throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        let original = fixture.repoConfig
        let other = RepoConfig(repoURL: "other/repo", branch: original.branch,
                               authorName: original.authorName, authorEmail: original.authorEmail,
                               vaultFolderName: original.vaultFolderName, gitState: original.gitState)
        state.repos = [fixture.repoConfig, other]
        let handler = CallbackURLHandler(appState: state)
        var url = URLComponents(string: "syncmd://x-callback-url/status")!
        url.queryItems = [URLQueryItem(name: "repo", value: fixture.repoConfig.vaultFolderName)]
        handler.handle(try XCTUnwrap(url.url))
        XCTAssertTrue(state.showError)
        XCTAssertNil(state.callbackNavigateToRepoID)
        XCTAssertFalse(state.isSyncing)
    }

    @MainActor
    func testConfigurationRejectsInvalidBranchBeforeChangingRemoteOrCredentials() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        for branch in ["bad..settings", "feature/.hidden", "topic.lock", "-option", "bad@{ref", "a b", "a\\b", "a\nb"] {
            let saved = await state.saveRepoConfiguration(
                id: fixture.repoConfig.id, repoURL: "changed/repo", branch: branch,
                authorName: "Changed", authorEmail: "changed@example.com", authMethod: .none, credentials: .none
            )
            XCTAssertFalse(saved, branch)
            XCTAssertEqual(state.repos.first, fixture.repoConfig, branch)
            XCTAssertTrue(fixture.repository.setRemoteURLCalls.isEmpty, "Invalid branch must not change origin")
        }
    }

    func testBranchNameValidationAcceptsGitBranchSyntax() {
        for name in ["main", "feature/notes", "release/v1.0", "مرحبا", "a@b", "topic.locked", "@"] {
            XCTAssertNil(GitBranchName.validationMessage(name), name)
        }
        for name in ["HEAD", "", "/topic", "topic/", "a//b", "a\0b", "a\tb", ".hidden", "a.", "a~b", "a^b", "a:b", "a?b", "a*b", "a[b", "a\u{7f}b"] {
            XCTAssertNotNil(GitBranchName.validationMessage(name), name)
        }
    }

    func testUnifiedDiffPreservesLinesForEveryFinalNewlineCombination() async throws {
        let fm = FileManager.default
        for oldLF in [false, true] {
            for newLF in [false, true] {
                let root = fm.temporaryDirectory.appendingPathComponent("eof-diff-\(UUID())")
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: root) }
                var repo: OpaquePointer?
                XCTAssertEqual(git_repository_init(&repo, root.path, 0), 0)
                if let repo { git_repository_free(repo) }
                let service = LocalGitService(localURL: root)
                let file = root.appendingPathComponent("note.md")
                try ("old 🌱" + (oldLF ? "\n" : "")).write(to: file, atomically: true, encoding: .utf8)
                try await service.stage(path: "note.md")
                do {
                    _ = try await service.commitAndPush(message: "Base", authorName: "Tests", authorEmail: "tests@example.com", pat: "")
                } catch { /* Local commit succeeds; no remote is configured. */ }
                try ("new 🌱" + (newLF ? "\n" : "")).write(to: file, atomically: true, encoding: .utf8)
                let diff = try await service.unifiedDiff(path: "note.md")
                let lines = diff.rawPatch.components(separatedBy: "\n")
                XCTAssertTrue(lines.contains("-old 🌱"), diff.rawPatch)
                XCTAssertTrue(lines.contains("+new 🌱"), diff.rawPatch)
                XCTAssertFalse(diff.rawPatch.contains("🌱<") || diff.rawPatch.contains("🌱>") || diff.rawPatch.contains("🌱="), diff.rawPatch)
                XCTAssertEqual(lines.filter { $0 == "\\ No newline at end of file" }.count, (oldLF ? 0 : 1) + (newLF ? 0 : 1))
            }
        }
    }

    func testRepositoryItemNamesRejectControlsSeparatorsAndOverlongUTF8() {
        for name in ["bad/name", "bad\\name", "bad:name", "bad\tname", "bad\nname", "bad\0name", "\tname", "name\r", "bad\u{7f}name", ".", "..", String(repeating: "é", count: 128)] {
            XCTAssertNotNil(RepositoryItemName.validationMessage(name), name)
        }
        for name in ["normal", "مرحبا 🌱", "a.b", " name with spaces ", String(repeating: "a", count: 255)] {
            XCTAssertNil(RepositoryItemName.validationMessage(name), name)
        }
        XCTAssertNil(RepositoryItemName.validationMessage(".gitignore"))
        XCTAssertNotNil(RepositoryItemName.validationMessage(".hidden", allowsLeadingDot: false))
        XCTAssertNotNil(RepositoryItemName.validationMessage(NoteFileName.finalName(for: String(repeating: "a", count: 253))))
    }

    func testBrowserDirectoryRenamePreservesContentsAndRejectsCollision() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("directory-rename-\(UUID())", isDirectory: true)
        let source = root.appendingPathComponent("notes", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let bytes = Data("nested content".utf8)
        try bytes.write(to: source.appendingPathComponent("note.md"))
        try Data("keep".utf8).write(to: root.appendingPathComponent("existing.md"))
        XCTAssertThrowsError(try RepositoryFileRename.rename(source, to: "existing.md", in: root))
        XCTAssertThrowsError(try RepositoryFileRename.rename(source, to: "bad/name", in: root))
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("note.md")), bytes)
        let moved = try RepositoryFileRename.rename(source, to: "مرحبا 🌱", in: root)
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("note.md")), bytes)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("existing.md"), encoding: .utf8), "keep")
        XCTAssertFalse(fm.fileExists(atPath: source.path))
    }

    @MainActor
    func testAppStateCloneHonorsConfiguredNonDefaultBranchAndContents() async throws {
        let fm = FileManager.default
        let source = try makeTemporaryGitRepository(prefix: "clone-branch-source")
        defer { try? fm.removeItem(at: source) }
        let service = LocalGitService(localURL: source)
        let file = source.appendingPathComponent("README.md")
        try "default branch".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        _ = try await service.commitLocal(message: "Default", authorName: "Tests", authorEmail: "tests@example.com")
        let original = try await service.repoInfo().branch
        try await service.createBranch(name: "qa/selected")
        try await service.switchBranch(name: "qa/selected")
        try "selected branch".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        let selectedSHA = try await service.commitLocal(message: "Selected", authorName: "Tests", authorEmail: "tests@example.com")
        try await service.switchBranch(name: original)
        let state = AppState(loadPersistedState: false)
        let config = RepoConfig(repoURL: source.absoluteString, branch: "qa/selected", authorName: "Tests", authorEmail: "tests@example.com", vaultFolderName: "clone-branch-\(UUID())")
        state.repos = [config]
        let destination = try XCTUnwrap(state.vaultURL(for: config.id))
        defer { try? fm.removeItem(at: destination) }
        await state.clone(repoID: config.id)
        XCTAssertFalse(state.showError, state.lastError ?? "")
        XCTAssertEqual(state.repo(id: config.id)?.gitState.branch, "qa/selected")
        XCTAssertEqual(state.repo(id: config.id)?.gitState.commitSHA, selectedSHA)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("README.md"), encoding: .utf8), "selected branch")
    }

    /// Issue #85: on a fresh install (no default save location) a new vault
    /// clones into the app's own Documents folder (Files › On My iPhone ›
    /// GitSync.md), and cloning again after the local vault was deleted, or
    /// emptied in Files, works too.
    @MainActor
    func testFreshCloneIntoAppDocumentsSucceedsAndRepeatsAfterLocalVaultIsDeleted() async throws {
        let fm = FileManager.default
        let source = try makeTemporaryGitRepository(prefix: "fresh-docs-source")
        defer { try? fm.removeItem(at: source) }
        let service = LocalGitService(localURL: source)
        try "# Notes".write(to: source.appendingPathComponent("Welcome.md"), atomically: true, encoding: .utf8)
        try await service.stage(path: "Welcome.md")
        let sha = try await service.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")

        let state = AppState(loadPersistedState: false)
        XCTAssertNil(state.defaultSaveLocationBookmarkData, "A fresh install has no default save location")
        let config = RepoConfig(repoURL: source.absoluteString, branch: "", authorName: "Tests",
                                authorEmail: "tests@example.com", vaultFolderName: "fresh-docs-\(UUID().uuidString.prefix(8))")
        state.repos = [config]
        let destination = try XCTUnwrap(state.vaultURL(for: config.id))
        defer { try? fm.removeItem(at: destination) }
        XCTAssertTrue(VaultFolderName.isContained(destination, in: AppState.appDocumentsDirectory))
        XCTAssertFalse(fm.fileExists(atPath: destination.path), "The vault folder does not exist before the first clone")

        func assertCloned(_ step: String) throws {
            XCTAssertFalse(state.showError, "\(step): \(state.lastError ?? "")")
            XCTAssertNil(state.lastError, step)
            XCTAssertEqual(state.repo(id: config.id)?.gitState.commitSHA, sha, step)
            XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Welcome.md"), encoding: .utf8), "# Notes", step)
            XCTAssertTrue(fm.fileExists(atPath: destination.appendingPathComponent(".git").path), step)
        }

        await state.clone(repoID: config.id)
        try assertCloned("first clone")

        // The user deletes the local vault folder, then clones again.
        try fm.removeItem(at: destination)
        state.repos[0].gitState = .empty
        await state.clone(repoID: config.id)
        try assertCloned("clone after deleting the vault folder")

        // The user deletes the vault's contents (as Files or Obsidian does),
        // leaving an empty folder behind.
        for item in try fm.contentsOfDirectory(atPath: destination.path) {
            try fm.removeItem(at: destination.appendingPathComponent(item))
        }
        state.repos[0].gitState = .empty
        await state.clone(repoID: config.id)
        try assertCloned("clone into the emptied vault folder")
    }

    @MainActor
    func testVaultPreflightRejectsMissingBranchInsteadOfPassingIt() async throws {
        let source = try makeTemporaryGitRepository(prefix: "missing-branch-source")
        defer { try? FileManager.default.removeItem(at: source) }
        let service = LocalGitService(localURL: source)
        try "base".write(to: source.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        _ = try await service.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let preflight = VaultPreflight(target: .init(name: "test", repoURL: source.absoluteString, branch: "missing-valid-name", transportPayload: "", gitHubToken: nil))
        preflight.stepDelay = .zero
        await preflight.run()
        XCTAssertNotEqual(preflight.phase, .ready, "A nonexistent branch must not pass preflight")
        XCTAssertEqual(preflight.checks.first { $0.kind == .branch }?.status, .failed)
        XCTAssertEqual(preflight.checks.first { $0.kind == .access }?.status, .passed)
    }

    @MainActor
    func testCloneUsesRemoteDefaultAndMissingBranchNeverFallsBack() async throws {
        let fm = FileManager.default
        let source = try makeTemporaryGitRepository(prefix: "clone-default-source")
        let parent = fm.temporaryDirectory.appendingPathComponent("clone-default-dest-\(UUID())")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: source); try? fm.removeItem(at: parent) }
        let service = LocalGitService(localURL: source)
        try "default".write(to: source.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        _ = try await service.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try await service.createBranch(name: "qa/default")
        try await service.switchBranch(name: "qa/default")
        let implicit = try await LocalGitService(localURL: parent.appendingPathComponent("implicit")).clone(remoteURL: source.absoluteString, pat: "")
        XCTAssertEqual(implicit.branch, "qa/default")
        let missing = parent.appendingPathComponent("missing")
        do {
            _ = try await LocalGitService(localURL: missing).clone(remoteURL: source.absoluteString, pat: "", branch: "missing-valid")
            XCTFail("Explicit missing branch must fail instead of cloning the default")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
        XCTAssertFalse(fm.fileExists(atPath: missing.appendingPathComponent("README.md").path))
        let check = try await LocalGitService.checkRemoteConnection(remoteURL: source.absoluteString, pat: "")
        XCTAssertTrue(check.branchNames.contains("qa/default"))
        let preflight = VaultPreflight(target: .init(name: "default", repoURL: source.absoluteString, branch: nil, transportPayload: "", gitHubToken: nil))
        preflight.stepDelay = .zero
        await preflight.run()
        XCTAssertEqual(preflight.phase, .ready)
        XCTAssertEqual(preflight.resolvedBranch, "qa/default")
        XCTAssertEqual(preflight.checks.first { $0.kind == .branch }?.status, .passed)
    }

    @MainActor
    func testInvalidCloneBranchIsRejectedBeforeAccessOrDestinationMutation() async throws {
        let state = AppState(loadPersistedState: false)
        let config = RepoConfig(repoURL: "file:///missing.git", branch: "bad..clone", authorName: "Tests", authorEmail: "tests@example.com", vaultFolderName: "invalid-clone-\(UUID())")
        state.repos = [config]
        let directory = try XCTUnwrap(state.vaultURL(for: config.id))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("preserved.md")
        try "keep".write(to: file, atomically: true, encoding: .utf8)
        await state.clone(repoID: config.id)
        XCTAssertEqual(state.lastError, "Please enter a valid Git branch name.")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "keep")
        let preflight = VaultPreflight(target: .init(name: "invalid", repoURL: "file:///missing.git", branch: "bad..clone", transportPayload: "", gitHubToken: nil))
        preflight.stepDelay = .zero
        await preflight.run()
        XCTAssertEqual(preflight.checks.first { $0.kind == .branch }?.status, .failed)
        XCTAssertEqual(preflight.checks.first { $0.kind == .access }?.status, .skipped)
    }

    func testSmoke() {
        XCTAssertTrue(true)
    }

    @MainActor
    func testCallbackPullMappingPreservesEveryTypedOutcome() {
        let updated = CallbackURLHandler.mapPullResult(.updated(branch: "main", commitSHA: "new"))
        XCTAssertEqual(updated.params, ["sha": "new", "updated": "true"])
        XCTAssertNil(updated.errorMessage)

        let current = CallbackURLHandler.mapPullResult(.upToDate(branch: "main", commitSHA: "same"))
        XCTAssertEqual(current.params, ["sha": "same", "updated": "false"])
        XCTAssertNil(current.errorMessage)

        let attention = CallbackURLHandler.mapPullResult(
            .updatedWithAttention(
                branch: "main",
                commitSHA: "saved",
                attention: .cancelledAfterUpdate
            )
        )
        XCTAssertEqual(attention.params, ["sha": "saved", "updated": "true"])
        XCTAssertNotNil(attention.errorMessage)

        let softStops: [RepositoryPullResult] = [
            .blockedByLocalChanges(branch: "main"),
            .diverged(branch: "main", aheadBy: 1, behindBy: 1),
            .remoteBranchMissing(branch: "main"),
            .wrongBranch(expected: "main", actual: "notes"),
            .authenticationOrTrustRequired(message: "authenticate", trustError: nil),
            .unavailable(message: "unavailable"),
            .cancelled,
            .failed(message: "failed")
        ]
        for outcome in softStops {
            let mapping = CallbackURLHandler.mapPullResult(outcome)
            XCTAssertEqual(mapping.params["updated"], "false", "\(outcome)")
            XCTAssertNotNil(mapping.errorMessage, "\(outcome)")
        }
        XCTAssertEqual(
            CallbackURLHandler.mapPullResult(.cancelled).errorMessage,
            RepositoryPullResult.cancellationMessage
        )
    }

    @MainActor
    func testCallbackPushAndSyncMappingsPreserveStatusesAndCompletedWork() {
        let pushed = CallbackURLHandler.mapPushResult(.pushed(commitSHA: "published"))
        XCTAssertEqual(pushed.params, ["sha": "published"])
        XCTAssertNil(pushed.errorMessage)

        let noChanges = CallbackURLHandler.mapPushResult(.noChanges)
        XCTAssertTrue(noChanges.params.isEmpty)
        XCTAssertNotNil(noChanges.errorMessage)

        for push in [
            RepositoryPushResult.blocked(message: "blocked"),
            .authenticationOrTrustRequired(message: "authenticate", trustError: nil),
            .failed(message: "failed")
        ] {
            let mapping = CallbackURLHandler.mapPushResult(push)
            XCTAssertTrue(mapping.params.isEmpty)
            XCTAssertNotNil(mapping.errorMessage)
        }

        let saved = CallbackURLHandler.mapPushResult(
            .commitSavedNotPushed(commitSHA: "local", message: "not published", trustError: nil)
        )
        XCTAssertEqual(saved.params, ["sha": "local", "commit_saved": "true"])
        XCTAssertEqual(saved.errorMessage, "not published")

        let synced = CallbackURLHandler.mapSyncResult(.init(
            outcome: .synced,
            pull: .updated(branch: "main", commitSHA: "incoming"),
            push: .pushed(commitSHA: "outgoing"),
            message: "complete"
        ))
        XCTAssertEqual(synced.params, ["pull_updated": "true", "sha": "outgoing"])
        XCTAssertNil(synced.errorMessage)

        let skipped = CallbackURLHandler.mapSyncResult(.init(
            outcome: .pushSkipped,
            pull: .upToDate(branch: "main", commitSHA: "current"),
            push: .noChanges,
            message: "nothing to publish"
        ))
        XCTAssertEqual(
            skipped.params,
            ["pull_updated": "false", "sha": "current", "push_skipped": "true"]
        )
        XCTAssertNil(skipped.errorMessage)

        let blockedAfterCommit = CallbackURLHandler.mapSyncResult(.init(
            outcome: .blocked,
            pull: .upToDate(branch: "main", commitSHA: "before"),
            push: .commitSavedNotPushed(
                commitSHA: "saved",
                message: "publication stopped",
                trustError: nil
            ),
            message: "publication stopped"
        ))
        XCTAssertEqual(
            blockedAfterCommit.params,
            ["pull_updated": "false", "sha": "saved", "commit_saved": "true"]
        )
        XCTAssertEqual(blockedAfterCommit.errorMessage, "publication stopped")

        let authenticationAfterPull = CallbackURLHandler.mapSyncResult(.init(
            outcome: .authenticationOrTrustRequired(message: "authenticate", trustError: nil),
            pull: .updated(branch: "main", commitSHA: "pulled"),
            push: .authenticationOrTrustRequired(message: "authenticate", trustError: nil),
            message: "authenticate"
        ))
        XCTAssertEqual(authenticationAfterPull.params, ["pull_updated": "true", "sha": "pulled"])
        XCTAssertEqual(authenticationAfterPull.errorMessage, "authenticate")

        let failed = CallbackURLHandler.mapSyncResult(.init(
            outcome: .failed(message: "failed"),
            pull: nil,
            push: .failed(message: "failed"),
            message: "failed"
        ))
        XCTAssertEqual(failed.params, ["pull_updated": "false"])
        XCTAssertEqual(failed.errorMessage, "failed")
    }

    @MainActor
    func testShortcutPushAndSyncMappingsReturnBlockedEntitiesAndThrowHardFailures() throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let repo = fixture.repoConfig

        let pushed = try GitShortcutRunner.pushOutcome(
            repo: repo,
            result: .pushed(commitSHA: "published")
        )
        XCTAssertEqual(pushed.entity.status, GitSyncResultEntity.statusPushed)
        XCTAssertEqual(pushed.entity.commitSHA, "published")

        let noChanges = try GitShortcutRunner.pushOutcome(repo: repo, result: .noChanges)
        XCTAssertEqual(noChanges.entity.status, GitSyncResultEntity.statusNoChanges)

        let blocked = try GitShortcutRunner.pushOutcome(
            repo: repo,
            result: .blocked(message: "needs attention")
        )
        XCTAssertEqual(blocked.entity.status, GitSyncResultEntity.statusBlocked)
        XCTAssertEqual(blocked.entity.message, "needs attention")

        XCTAssertThrowsError(
            try GitShortcutRunner.pushOutcome(
                repo: repo,
                result: .authenticationOrTrustRequired(message: "authenticate", trustError: nil)
            )
        ) { error in
            guard case GitShortcutError.authenticationRequired = error else {
                return XCTFail("Authentication must throw the customer-visible authentication error: \(error)")
            }
        }
        XCTAssertThrowsError(
            try GitShortcutRunner.pushOutcome(repo: repo, result: .failed(message: "hard failure"))
        ) { error in
            guard case GitShortcutError.operationFailed = error else {
                return XCTFail("Hard push failures must throw: \(error)")
            }
        }

        let synced = try GitShortcutRunner.syncOutcome(
            repo: repo,
            result: .init(
                outcome: .synced,
                pull: .updated(branch: "main", commitSHA: "incoming"),
                push: .pushed(commitSHA: "outgoing"),
                message: "complete"
            )
        )
        XCTAssertEqual(synced.entity.status, GitSyncResultEntity.statusPushed)
        XCTAssertEqual(synced.entity.commitSHA, "outgoing")

        let syncBlocked = try GitShortcutRunner.syncOutcome(
            repo: repo,
            result: .init(
                outcome: .blocked,
                pull: .upToDate(branch: "main", commitSHA: "before"),
                push: .commitSavedNotPushed(
                    commitSHA: "saved",
                    message: "publication stopped",
                    trustError: nil
                ),
                message: "publication stopped"
            )
        )
        XCTAssertEqual(syncBlocked.entity.status, GitSyncResultEntity.statusBlocked)
        XCTAssertEqual(syncBlocked.entity.commitSHA, "saved")

        XCTAssertThrowsError(
            try GitShortcutRunner.syncOutcome(
                repo: repo,
                result: .init(
                    outcome: .authenticationOrTrustRequired(message: "authenticate", trustError: nil),
                    pull: nil,
                    push: nil,
                    message: "authenticate"
                )
            )
        ) { error in
            guard case GitShortcutError.authenticationRequired = error else {
                return XCTFail("Sync authentication must throw: \(error)")
            }
        }
    }

    @discardableResult
    private func commitLocalFixtureChanges(
        using service: LocalGitService,
        message: String,
        authorName: String = "SyncMD Tests",
        authorEmail: String = "tests@example.com"
    ) async throws -> String {
        // Fixture setup should never depend on an expected push failure from a
        // repository without an origin remote. Keep local-git tests deterministic
        // by committing only the staged index when the test is not exercising push.
        try await service.commitLocal(
            message: message,
            authorName: authorName,
            authorEmail: authorEmail
        )
    }

    func testFixtureFactoryBuildsDeterministicCleanDirtyDivergedAndConflictedStates() throws {
        for state in GitFixtureState.allCases {
            let fixtureA = try GitFixtureFactory.make(state: state)
            defer { fixtureA.cleanup() }

            let fixtureB = try GitFixtureFactory.make(state: state)
            defer { fixtureB.cleanup() }

            XCTAssertEqual(fixtureA.snapshot(), fixtureB.snapshot(), "Fixture state \(state.rawValue) should be deterministic")
            XCTAssertEqual(fixtureA.repoInfo.changeCount, state.expectedChangeCount)
            XCTAssertEqual(fixtureB.repoInfo.changeCount, state.expectedChangeCount)
        }
    }

    @MainActor
    func testAppStateDetectChangesUsesInjectedGitRepositoryFactory() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        appState.detectChanges(repoID: fixture.repoConfig.id)

        for _ in 0..<20 {
            if appState.changeCounts[fixture.repoConfig.id] == fixture.repoInfo.changeCount {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(appState.changeCounts[fixture.repoConfig.id], fixture.repoInfo.changeCount)
    }

    @MainActor
    func testExternalHEADInvalidatesRedesignedHistoryDecorationCaches() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository },
                             reposFileURL: fixture.rootURL.appendingPathComponent("repos.json"), loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let id = fixture.repoConfig.id
        let oldSHA = fixture.repoConfig.gitState.commitSHA
        state.commitRefLabelsByRepo[id] = [oldSHA: [GitRefLabel(name: "main", kind: .localBranch)]]
        state.commitExtrasByRepo[id] = [oldSHA: GitCommitExtras(parentCount: 1, fileCount: 2)]
        let newSHA = String(repeating: "e", count: 40)
        fixture.repository.repoInfoResult = LocalRepoInfo(branch: "main", commitSHA: newSHA, changeCount: 7)
        state.detectChanges(repoID: id)
        for _ in 0..<80 {
            if state.changeCounts[id] == 7 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(state.changeCounts[id], 7, "The actual status scan must have published")
        XCTAssertEqual(state.repo(id: id)?.gitState.commitSHA, newSHA)
        XCTAssertNil(state.commitRefLabelsByRepo[id], "Ref-label cache added by the redesign must invalidate too")
        XCTAssertNil(state.commitExtrasByRepo[id], "Replaced history must not retain old decoration cache ownership")
    }

    @MainActor
    func testExternalHEADRejectsSuspendedHistoryDecorationPublication() async throws {
        try await verifyHistoryDecorationPublication(adoptExternalHEAD: true)
    }

    @MainActor
    func testReplacementDecorationReadRetainsOwnershipAfterOldCompletion() async throws {
        try await verifyHistoryDecorationPublication(adoptExternalHEAD: false)
    }

    @MainActor
    private func verifyHistoryDecorationPublication(adoptExternalHEAD: Bool) async throws {
        let fm = FileManager.default
        let temporary = try makeTemporaryGitRepository(prefix: "HistoryDecorationOwnership")
        let root = AppState.appDocumentsDirectory.appendingPathComponent(temporary.lastPathComponent, isDirectory: true)
        try fm.moveItem(at: temporary, to: root)
        do {
            var repository: OpaquePointer?
            defer { if let repository { git_repository_free(repository) } }
            XCTAssertEqual(git_repository_open(&repository, root.path), 0)
            XCTAssertEqual(git_repository_set_head(repository, "refs/heads/main"), 0)
        }
        let persistence = fm.temporaryDirectory.appendingPathComponent("decoration-\(UUID().uuidString).json")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: persistence) }
        let note = root.appendingPathComponent("Note.md")
        let native = LocalGitService(localURL: root)
        try "base\n".write(to: note, atomically: true, encoding: .utf8)
        try await native.stage(path: "Note.md")
        let oldSHA = try await native.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let gates = CommitCachePublicationGates()
        let oldGate = AsyncGate(), newGate = AsyncGate()
        let oldReady = expectation(description: "Old decoration read finished Git work")
        let newReady = expectation(description: "Replacement decoration read finished Git work")
        await gates.configure(history: [(oldGate, oldReady), (newGate, newReady)], detail: [])
        defer { Task { await oldGate.open(); await newGate.open() } }
        let state = AppState(reposFileURL: persistence, loadPersistedState: false,
                             commitCachePublicationHook: { _, oid in await gates.wait(isDetail: oid != nil) })
        var repo = RepoConfig(repoURL: "", branch: "main", authorName: "Tests",
                              authorEmail: "tests@example.com", vaultFolderName: root.lastPathComponent)
        repo.gitState.commitSHA = oldSHA
        state.repos = [repo]
        state.commitHistoryByRepo[repo.id] = [cacheSummary(oldSHA)]
        let oldRead = Task { await state.loadHistoryDecorations(repoID: repo.id) }
        await fulfillment(of: [oldReady], timeout: 3)

        // Independent native Git mutation, not an AppState action. The old
        // read has released all native resources and is held before publishing.
        try "external commit\n".write(to: note, atomically: true, encoding: .utf8)
        try await native.stage(path: "Note.md")
        let newSHA = try await native.commitLocal(message: "External", authorName: "Tests", authorEmail: "tests@example.com")
        if adoptExternalHEAD {
            state.detectChanges(repoID: repo.id)
            for _ in 0..<80 {
                if state.repo(id: repo.id)?.gitState.commitSHA == newSHA { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(state.repo(id: repo.id)?.gitState.commitSHA, newSHA)
        }
        state.commitHistoryByRepo[repo.id] = [cacheSummary(newSHA)]
        let newRead = Task { await state.loadHistoryDecorations(repoID: repo.id) }
        await fulfillment(of: [newReady], timeout: 3)
        await oldGate.open()
        await oldRead.value
        XCTAssertNil(state.commitRefLabelsByRepo[repo.id], "Obsolete labels must not publish while the replacement is held")
        XCTAssertNil(state.commitExtrasByRepo[repo.id], "Obsolete extras must not publish while the replacement is held")
        await newGate.open()
        await newRead.value
        XCTAssertTrue(state.commitRefLabelsByRepo[repo.id]?[newSHA]?.contains(GitRefLabel(name: "main", kind: .localBranch)) == true)
        XCTAssertNil(state.commitRefLabelsByRepo[repo.id]?[oldSHA])
        XCTAssertEqual(state.commitExtrasByRepo[repo.id]?[newSHA], GitCommitExtras(parentCount: 1, fileCount: 1))
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "external commit\n")
    }

    @MainActor
    func testStatusRefreshAdoptsExternalCommitWithoutWritingWorkingCopy() async throws {
        try await assertStatusRefreshAdoptsExternalHEAD(switchBranch: false)
    }

    @MainActor
    func testStatusRefreshAdoptsExternalBranchSwitchWithoutWritingWorkingCopy() async throws {
        try await assertStatusRefreshAdoptsExternalHEAD(switchBranch: true)
    }

    @MainActor
    private func assertStatusRefreshAdoptsExternalHEAD(switchBranch: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("SyncMD-ExternalHEAD-\(UUID().uuidString)")
        let vault = root.appendingPathComponent("vault")
        try fm.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        var gitRepo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&gitRepo, vault.path, 0), 0)
        if let gitRepo { git_repository_free(gitRepo) }

        // A separate client mutates the same repository, without going through
        // AppState's mutation tracking or its Git Tools entry points.
        let externalClient = LocalGitService(localURL: vault)
        let note = vault.appendingPathComponent("Note.md")
        try "initial note\n".write(to: note, atomically: true, encoding: .utf8)
        try await externalClient.stage(path: "Note.md")
        let initialSHA = try await commitLocalFixtureChanges(using: externalClient, message: "Initial")
        let initialInfo = try await externalClient.repoInfo()
        var repo = RepoConfig(repoURL: "owner/repo", branch: "automatic-sync", authorName: "Tests",
                              authorEmail: "tests@example.com", vaultFolderName: "vault")
        repo.gitState = GitState(commitSHA: initialSHA, treeSHA: "legacy-tree", branch: initialInfo.branch,
                                 blobSHAs: ["Note.md": "legacy-blob"], lastSyncDate: Date(timeIntervalSince1970: 100))
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "automatic-sync")
        let settings = root.appendingPathComponent("repos.json")
        let appState = AppState(gitRepositoryFactory: { _ in LocalGitService(localURL: vault) },
                                reposFileURL: settings, loadPersistedState: false)
        appState.repos = [repo]
        XCTAssertTrue(appState.saveRepos())
        await appState.loadCommitHistory(repoID: repo.id, pageSize: 1, reset: true)
        await appState.loadCommitDetail(repoID: repo.id, oid: initialSHA)
        await appState.loadBranches(repoID: repo.id)
        XCTAssertEqual(appState.commitHistoryByRepo[repo.id]?.first?.oid, initialSHA)
        XCTAssertEqual(appState.commitHistoryHasMoreByRepo[repo.id], true)
        XCTAssertNotNil(appState.commitDetailByRepo[repo.id]?[initialSHA])

        if switchBranch {
            try await externalClient.createBranch(name: "external-notes")
            try await externalClient.switchBranch(name: "external-notes")
        }
        try "externally committed note\n".write(to: note, atomically: true, encoding: .utf8)
        try await externalClient.stage(path: "Note.md")
        let newSHA = try await commitLocalFixtureChanges(using: externalClient, message: "External commit")
        if switchBranch {
            // Make the final external operation a switch to a different HEAD.
            try await externalClient.switchBranch(name: initialInfo.branch)
            try await externalClient.switchBranch(name: "external-notes")
        }
        // Include uncommitted bytes: observing HEAD must not check out, stage,
        // discard, or hydrate any file (nor change the index or refs).
        try "unsaved local edits\n".write(to: note, atomically: true, encoding: .utf8)
        let beforeRefresh = try repositoryFileSnapshot(at: vault)
        appState.detectChanges(repoID: repo.id)
        await waitUntil(timeout: .seconds(10)) { appState.changeCounts[repo.id] != nil }

        let observed = try XCTUnwrap(appState.repo(id: repo.id))
        XCTAssertEqual(observed.gitState.commitSHA, newSHA)
        XCTAssertEqual(observed.gitState.branch, switchBranch ? "external-notes" : initialInfo.branch)
        XCTAssertEqual(observed.branch, repo.branch)
        XCTAssertEqual(observed.assist, repo.assist)
        XCTAssertEqual(observed.gitState.treeSHA, repo.gitState.treeSHA)
        XCTAssertEqual(observed.gitState.blobSHAs, repo.gitState.blobSHAs)
        XCTAssertEqual(observed.gitState.lastSyncDate, repo.gitState.lastSyncDate)
        XCTAssertEqual(appState.changeCounts[repo.id], 1)
        XCTAssertNil(appState.commitHistoryByRepo[repo.id])
        XCTAssertNil(appState.commitHistoryHasMoreByRepo[repo.id])
        XCTAssertNil(appState.commitDetailByRepo[repo.id])
        if switchBranch { XCTAssertEqual(appState.branchesByRepo[repo.id], .empty) }
        XCTAssertEqual(try repositoryFileSnapshot(at: vault), beforeRefresh)
        let persisted = try XCTUnwrap(RepoPersistenceStore.shared.load(from: settings).first)
        XCTAssertEqual(persisted.gitState, observed.gitState)
        XCTAssertEqual(persisted.branch, repo.branch)
        XCTAssertEqual(persisted.assist, repo.assist)
        // Reload from the new HEAD rather than append pages from the old one.
        await appState.loadCommitHistory(repoID: repo.id, pageSize: 1)
        XCTAssertEqual(appState.commitHistoryByRepo[repo.id]?.map(\.oid), [newSHA])
    }

    private func repositoryFileSnapshot(at root: URL) throws -> [String: Data] {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
        var files: [String: Data] = [:]
        for case let file as URL in enumerator {
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                files[String(file.path.dropFirst(root.path.count))] = try Data(contentsOf: file)
            }
        }
        return files
    }

    @MainActor
    func testStatusRefreshSameHEADBranchSwitchPreservesHistoryAndSyncConfiguration() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository },
                             reposFileURL: fixture.rootURL.appendingPathComponent("repos.json"), loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        // Presence of these cache entries distinguishes invalidation from a no-op.
        state.commitHistoryByRepo[fixture.repoConfig.id] = []
        state.commitHistoryHasMoreByRepo[fixture.repoConfig.id] = true
        state.commitDetailByRepo[fixture.repoConfig.id] = [:]
        fixture.repository.repoInfoResult = LocalRepoInfo(branch: "other", commitSHA: fixture.repoInfo.commitSHA, changeCount: 0)
        state.detectChanges(repoID: fixture.repoConfig.id)
        await waitUntil { state.changeCounts[fixture.repoConfig.id] != nil }
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.gitState.branch, "other")
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.branch, "main")
        XCTAssertNotNil(state.commitHistoryByRepo[fixture.repoConfig.id])
        XCTAssertEqual(state.commitHistoryHasMoreByRepo[fixture.repoConfig.id], true)
        XCTAssertNotNil(state.commitDetailByRepo[fixture.repoConfig.id])
        // An unchanged refresh should not rewrite the settings file.
        let settings = fixture.rootURL.appendingPathComponent("repos.json")
        let modified = try settings.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        state.changeCounts[fixture.repoConfig.id] = nil
        state.detectChanges(repoID: fixture.repoConfig.id)
        await waitUntil { state.changeCounts[fixture.repoConfig.id] != nil }
        XCTAssertEqual(try settings.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified)
    }

    @MainActor
    func testStatusRefreshFailurePreservesPersistedHEADAndBranch() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let settings = fixture.rootURL.appendingPathComponent("repos.json")
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, reposFileURL: settings, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        XCTAssertTrue(state.saveRepos())
        let persistedBytes = try Data(contentsOf: settings)
        fixture.repository.repoInfoResults = [.failure(LocalGitError.libgit2("Read HEAD failed"))]
        state.detectChanges(repoID: fixture.repoConfig.id)
        await waitUntil { state.changeCounts[fixture.repoConfig.id] != nil }
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.gitState, fixture.repoConfig.gitState)
        XCTAssertEqual(try Data(contentsOf: settings), persistedBytes)
    }

    @MainActor
    func testStatusRefreshDiscardsStaleHEADAndRunsQueuedScanAfterMutation() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let oldGate = AsyncGate()
        let freshGate = AsyncGate()
        let freshSHA = String(repeating: "f", count: 40)
        fixture.repository.repoInfoResults = [
            .success(LocalRepoInfo(branch: "stale", commitSHA: String(repeating: "a", count: 40), changeCount: 7)),
            .success(LocalRepoInfo(branch: "fresh", commitSHA: freshSHA, changeCount: 2))
        ]
        fixture.repository.repoInfoGates = [oldGate, freshGate]
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository },
                             reposFileURL: fixture.rootURL.appendingPathComponent("repos.json"), loadPersistedState: false)
        let repo = fixture.repoConfig
        state.repos = [repo]
        state.commitHistoryByRepo[repo.id] = []
        state.commitHistoryHasMoreByRepo[repo.id] = true
        state.commitDetailByRepo[repo.id] = [:]
        state.detectChanges(repoID: repo.id)
        await waitUntil { fixture.repository.repoInfoCallCount == 1 }
        // Saving configuration advances the existing mutation generation and
        // queues a scan while the first observation is still in flight.
        let saved = await state.saveRepoConfiguration(id: repo.id, repoURL: repo.repoURL, branch: "automatic-sync",
                                                       authorName: repo.authorName, authorEmail: repo.authorEmail,
                                                       authMethod: .none, credentials: .none)
        XCTAssertTrue(saved)
        await oldGate.open()
        await waitUntil { fixture.repository.repoInfoCallCount == 2 }
        XCTAssertEqual(state.repo(id: repo.id)?.gitState, repo.gitState)
        XCTAssertNil(state.changeCounts[repo.id])
        XCTAssertNotNil(state.commitHistoryByRepo[repo.id])
        XCTAssertEqual(state.commitHistoryHasMoreByRepo[repo.id], true)
        XCTAssertNotNil(state.commitDetailByRepo[repo.id])
        await freshGate.open()
        await waitUntil { state.changeCounts[repo.id] == 2 }
        XCTAssertEqual(state.repo(id: repo.id)?.gitState.commitSHA, freshSHA)
        XCTAssertEqual(state.repo(id: repo.id)?.gitState.branch, "fresh")
        XCTAssertEqual(state.repo(id: repo.id)?.branch, "automatic-sync")
        XCTAssertNil(state.commitHistoryByRepo[repo.id])
        XCTAssertEqual(fixture.repository.repoInfoCallCount, 2)
    }

    @MainActor
    func testAppStatePromptsBeforeStagingAutoLFSCandidate() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }
        fixture.repository.lfsAutoTrackingCandidatesResult = [
            GitLFSAutoTrackingCandidate(
                path: "Video.mov",
                sizeBytes: 12_000_000,
                patterns: ["*.mov", "*.MOV"],
                reason: .knownBinaryExtension("mov")
            )
        ]

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.stageFile(repoID: fixture.repoConfig.id, path: "Video.mov")

        XCTAssertNotNil(appState.pendingLFSAutoTrackingConfirmation)
        XCTAssertTrue(fixture.repository.stagedPaths.isEmpty)
        XCTAssertEqual(fixture.repository.lfsAutoTrackingCandidatePathRequests, [["Video.mov"]])

        await appState.confirmPendingLFSAutoTracking(useLFS: true)

        XCTAssertNil(appState.pendingLFSAutoTrackingConfirmation)
        XCTAssertEqual(fixture.repository.stagedPaths, ["Video.mov"])
        XCTAssertEqual(fixture.repository.lfsAutoTrackStageFlags, [true])
    }

    func testOAuthCallbackParserValidatesURLStateBeforeToken() throws {
        XCTAssertEqual(
            try OAuthService.parseCallbackURL(URL(string: "syncmd://auth?state=expected&token=secret"), expectedState: "expected"),
            "secret"
        )

        for url in [
            "syncmd://auth?token=secret",
            "syncmd://auth?state=&token=secret",
            "syncmd://auth?state=wrong&token=secret"
        ] {
            XCTAssertThrowsError(try OAuthService.parseCallbackURL(URL(string: url), expectedState: "expected")) { error in
                guard case OAuthError.stateMismatch = error else { return XCTFail("Expected stateMismatch, got \(error)") }
            }
        }
        XCTAssertThrowsError(try OAuthService.parseCallbackURL(URL(string: "syncmd://auth?state=expected"), expectedState: "expected")) { error in
            guard case OAuthError.noToken = error else { return XCTFail("Expected noToken, got \(error)") }
        }
        XCTAssertThrowsError(try OAuthService.parseCallbackURL(URL(string: "syncmd://auth?state=expected&token="), expectedState: "expected")) { error in
            guard case OAuthError.noToken = error else { return XCTFail("Expected noToken, got \(error)") }
        }
        for url in [
            "syncmd://other?state=expected&token=secret",
            "https://auth?state=expected&token=secret",
            "syncmd://auth/path?state=expected&token=secret",
            "syncmd://auth?state=expected&state=expected&token=secret",
            "syncmd://auth?state=expected&token=secret&token=other"
        ] {
            XCTAssertThrowsError(try OAuthService.parseCallbackURL(URL(string: url), expectedState: "expected"))
        }
    }

    func testGitHubAppLinkStartAndCallbackAreStrictlyStateBound() throws {
        let state = String(repeating: "a", count: 43)
        let start = GitHubAppLinkStartResponse(
            ok: true,
            state: state,
            url: URL(string: "https://github.com/apps/gitsync-md-push-sync/installations/new?state=\(state)")!
        )
        XCTAssertNoThrow(try GitHubAppLinkService.validateStart(start))
        XCTAssertNoThrow(try GitHubAppLinkService.parseCallbackURL(
            URL(string: "syncmd://github-app?state=\(state)&result=connected"),
            expectedState: state
        ))

        XCTAssertThrowsError(try GitHubAppLinkService.parseCallbackURL(
            URL(string: "syncmd://github-app?state=wrong&result=connected"),
            expectedState: state
        )) { error in
            XCTAssertEqual(error as? GitHubAppLinkError, .stateMismatch)
        }
        for url in [
            "https://github-app?state=\(state)&result=connected",
            "syncmd://github-app/path?state=\(state)&result=connected",
            "syncmd://github-app?state=\(state)&state=\(state)&result=connected",
            "syncmd://github-app?state=\(state)&result=connected&error=cancelled",
            "syncmd://github-app?state=\(state)&result=unknown"
        ] {
            XCTAssertThrowsError(try GitHubAppLinkService.parseCallbackURL(
                URL(string: url),
                expectedState: state
            ))
        }
    }

    func testGitHubAppLinkCallbackMapsBoundedRelayErrors() {
        let state = String(repeating: "b", count: 43)
        for (code, expected) in [
            ("cancelled", GitHubAppLinkError.cancelled),
            ("authorization_failed", GitHubAppLinkError.authorizationFailed),
            ("account_owner_required", GitHubAppLinkError.accountOwnerRequired),
            ("verification_failed", GitHubAppLinkError.verificationFailed)
        ] {
            XCTAssertThrowsError(try GitHubAppLinkService.parseCallbackURL(
                URL(string: "syncmd://github-app?state=\(state)&result=error&error=\(code)"),
                expectedState: state
            )) { error in
                XCTAssertEqual(error as? GitHubAppLinkError, expected)
            }
        }
    }

    func testGitHubAppLinkStartRejectsOffOriginOrMismatchedState() {
        let state = String(repeating: "c", count: 43)
        for url in [
            "https://evil.example/apps/gitsync/installations/new?state=\(state)",
            "http://github.com/apps/gitsync/installations/new?state=\(state)",
            "https://github.com/apps/gitsync/installations/new?state=wrong",
            "https://github.com/settings/installations?state=\(state)"
        ] {
            let start = GitHubAppLinkStartResponse(ok: true, state: state, url: URL(string: url)!)
            XCTAssertThrowsError(try GitHubAppLinkService.validateStart(start))
        }
    }

    func testGitHubAppStatusDecodesEpochMillisecondsWithoutReceivingCredentials() throws {
        let data = Data(#"{"ok":true,"installations":[{"id":123,"accountLogin":"octo-org","accountType":"Organization","repositorySelection":"all","htmlURL":"https://github.com/settings/installations/123","status":"active","connectedAt":1800000000123}]}"#.utf8)
        let status = try JSONDecoder().decode(GitHubAppLinkStatusResponse.self, from: data)
        let installations = try GitHubAppLinkService.validateStatus(status)
        XCTAssertEqual(installations.count, 1)
        XCTAssertTrue(status.ok)
        XCTAssertEqual(status.installations.first?.id, 123)
        XCTAssertEqual(status.installations.first?.accountLogin, "octo-org")
        XCTAssertEqual(status.installations.first?.coversAllRepositories, true)
        let connectedDate = try XCTUnwrap(status.installations.first?.connectedDate)
        XCTAssertEqual(connectedDate.timeIntervalSince1970, 1_800_000_000.123, accuracy: 0.001)
        let wireText = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(wireText.contains("token"))
        XCTAssertFalse(wireText.contains("authorizingUser"))
    }

    func testGitHubAppStatusRejectsOffOriginManagementURL() throws {
        let installation = PushSyncGitHubInstallation(
            id: 123,
            accountLogin: "octo-org",
            accountType: "Organization",
            repositorySelection: "all",
            htmlURL: try XCTUnwrap(URL(string: "https://evil.example/installations/123")),
            status: "active",
            connectedAt: 1
        )
        XCTAssertThrowsError(try GitHubAppLinkService.validateStatus(
            GitHubAppLinkStatusResponse(ok: true, installations: [installation])
        )) { error in
            XCTAssertEqual(error as? GitHubAppLinkError, .verificationFailed)
        }
    }

    func testGitHubAppDeviceRequestBodiesContainOnlyOpaqueDeviceLinkage() throws {
        let deviceData = PushSyncManager.makeDeviceRequestBody(deviceSecret: "opaque-device")
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: deviceData) as? [String: String],
            ["deviceSecret": "opaque-device"]
        )
        let unlinkData = PushSyncManager.makeInstallationRequestBody(
            deviceSecret: "opaque-device",
            installationID: 123
        )
        let unlink = try XCTUnwrap(JSONSerialization.jsonObject(with: unlinkData) as? [String: Any])
        XCTAssertEqual(unlink["deviceSecret"] as? String, "opaque-device")
        XCTAssertEqual(unlink["installationID"] as? Int, 123)
        XCTAssertEqual(unlink.count, 2)
    }

    func testRepositoryPullRunnerMapsThrownCancellationWithoutRetry() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }
        let before = fixture.snapshot()
        fixture.repository.executePullOnlyResult = .failure(CancellationError())

        let result = await RepositoryPullRunner().run(repository: fixture.repository, credentials: "")

        XCTAssertEqual(result, .cancelled)
        XCTAssertFalse(result.completedWithoutAttention)
        XCTAssertNil(result.newCommitSHA)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 1)
        XCTAssertEqual(fixture.repository.pullFastForwardCallCount, 0)
        XCTAssertEqual(fixture.snapshot(), before)
    }

    func testRepositoryPullRunnerPreExecutionCancellationNeverCallsRepository() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        let task = Task {
            await gate.wait()
            return await RepositoryPullRunner().run(repository: fixture.repository, credentials: "")
        }
        task.cancel()
        await gate.open()
        let result = await task.value

        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 0)
    }

    @MainActor
    func testAppStateQueuedPullCancellationClearsIndicatorsAndAllowsExplicitRetry() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }
        let before = fixture.snapshot()
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let repoID = fixture.repoConfig.id
        let url = try XCTUnwrap(state.vaultURL(for: repoID))
        let gate = AsyncGate()
        let holding = expectation(description: "repository lease held")
        let holder = Task {
            try await RepositoryOperationCoordinator.shared.withRepository(at: url) {
                holding.fulfill()
                await gate.wait()
            }
        }
        await fulfillment(of: [holding], timeout: 2)
        let pull = Task { await state.pullOnly(repoID: repoID, showsProgressDelay: false, cancellationFeedback: .warning) }
        var queued = 0
        for _ in 0..<200 {
            queued = await RepositoryOperationCoordinator.shared.queuedOperationCount(at: url)
            if queued > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(queued, 1)
        XCTAssertTrue(state.isSyncing)
        XCTAssertEqual(state.syncingRepoID, repoID)
        pull.cancel()
        let result = await pull.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
        XCTAssertNil(state.lastError)
        XCTAssertEqual(state.pullOutcomeByRepo[repoID]?.kind, .cancelled)
        XCTAssertEqual(state.pullOutcomeByRepo[repoID]?.message, RepositoryPullResult.cancellationMessage)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 0)
        XCTAssertEqual(state.repo(id: repoID)?.gitState.commitSHA, fixture.repoConfig.gitState.commitSHA)
        XCTAssertEqual(state.repo(id: repoID)?.gitState.lastSyncDate, fixture.repoConfig.gitState.lastSyncDate)
        XCTAssertEqual(fixture.snapshot(), before)
        await gate.open()
        try await holder.value

        let retry = await state.pullOnly(repoID: repoID, showsProgressDelay: false)
        XCTAssertEqual(retry, .upToDate(branch: "main", commitSHA: fixture.repoConfig.gitState.commitSHA))
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 1)
        XCTAssertEqual(state.pullOutcomeByRepo[repoID]?.kind, .upToDate)
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
    }

    @MainActor
    func testAppStateThrownCancellationIsNotErrorOrLegacySuccess() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }
        fixture.repository.executePullOnlyResult = .failure(CancellationError())
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let result = await state.pullOnly(repoID: fixture.repoConfig.id, showsProgressDelay: false, cancellationFeedback: .warning)
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .cancelled)
        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.message, RepositoryPullResult.cancellationMessage)
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
        XCTAssertNil(state.lastError)
        let legacySucceeded = await state.pull(repoID: fixture.repoConfig.id, showsProgressDelay: false)
        XCTAssertFalse(legacySucceeded)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 2, "Each explicit request runs once; no automatic retries")
    }

    @MainActor
    func testAppStatePreExecutionCancellationDoesNotReportDemoSuccess() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        state.isDemoMode = true
        let gate = AsyncGate()
        let pull = Task {
            await gate.wait()
            return await state.pullOnly(repoID: fixture.repoConfig.id, showsProgressDelay: false)
        }
        pull.cancel()
        await gate.open()
        let result = await pull.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.gitState.lastSyncDate, fixture.repoConfig.gitState.lastSyncDate)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 0)
    }

    @MainActor
    func testCancellationAutomationMappingsProvideGuidanceWithoutRawErrorOrSuccess() {
        let message = RepositoryPullResult.cancellationMessage
        XCTAssertFalse(message.contains("Swift.CancellationError"))
        XCTAssertFalse(message.contains("error 1"))
        let callback = CallbackURLHandler.mapPullResult(.cancelled)
        XCTAssertEqual(callback.params, ["updated": "false"])
        XCTAssertEqual(callback.errorMessage, message)
        let shortcut = GitShortcutPullResult(repositoryName: "Notes", status: .init(result: .cancelled), message: message)
        XCTAssertEqual(shortcut.status, .cancelled)
        XCTAssertTrue(shortcut.needsAttention)
        XCTAssertTrue(shortcut.dialog.contains(message))
        let summary = GitShortcutPullSummary(results: [shortcut, shortcut]).dialog
        XCTAssertTrue(summary.contains(message))
        XCTAssertFalse(summary.contains("Swift.CancellationError"))
        XCTAssertTrue(summary.contains("Pull interrupted (2)"), "Use an invariant localized status title, not a quantity-dependent translated adjective")
        XCTAssertTrue(summary.hasPrefix("Pull (2):"), "A batch containing cancellation must not claim every repository was pulled")
        let updated = GitShortcutPullResult(repositoryName: "Control", status: .updated, message: "Fixture updated")
        for count in [0, 1, 2, 5] {
            let mixed = GitShortcutPullSummary(results: [updated] + Array(repeating: shortcut, count: count)).dialog
            if count == 0 {
                XCTAssertFalse(mixed.contains("Pull interrupted"))
            } else {
                XCTAssertTrue(mixed.contains("Pull interrupted (\(count))"))
                XCTAssertTrue(mixed.hasPrefix("Pull (\(count + 1)):"))
            }
        }
        XCTAssertEqual(GitShortcutPullSummary(results: [shortcut]).dialog, shortcut.dialog)
        XCTAssertTrue(GitShortcutPullSummary(results: [updated, updated]).dialog.hasPrefix("Pulled 2 "))
        let reconciliation = RepositoryReconciliationResult.pullOnly(.cancelled)
        XCTAssertEqual(reconciliation.outcome, .blocked)
        XCTAssertFalse(reconciliation.isFailure)
        XCTAssertFalse(reconciliation.didTransferData)
        XCTAssertNil(reconciliation.finalLocalCommitSHA)
        XCTAssertEqual(reconciliation.message, message)
    }

    @MainActor
    func testSyncStopsBeforePushWhenPullIsCancelled() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }
        fixture.repository.executePullOnlyResult = .failure(CancellationError())
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let result = await state.syncRepository(repoID: fixture.repoConfig.id)
        XCTAssertEqual(result.pull, .cancelled)
        XCTAssertEqual(result.outcome, .blocked)
        XCTAssertNil(result.push)
        XCTAssertEqual(result.message, RepositoryPullResult.cancellationMessage)
        XCTAssertEqual(fixture.repository.commitLocalCallCount, 0)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 0)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
        let callback = CallbackURLHandler.mapSyncResult(result)
        XCTAssertEqual(callback.params, ["pull_updated": "false"])
        XCTAssertEqual(callback.errorMessage, RepositoryPullResult.cancellationMessage)
    }

    func testRepositoryPullRunnerReturnsTypedOutcomesWithoutMutatingBlockedRepo() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }
        fixture.repository.pullPlanResult = PullPlan(
            action: .blockedByLocalChanges,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: "9999999999999999999999999999999999999999",
            hasLocalChanges: true,
            aheadBy: 0,
            behindBy: 1
        )

        let result = await RepositoryPullRunner().run(repository: fixture.repository, credentials: "")
        XCTAssertEqual(result, .blockedByLocalChanges(branch: "main"))
        XCTAssertEqual(fixture.repository.pullPlanCallCount, 1)
        XCTAssertEqual(fixture.repository.pullFastForwardCallCount, 0)
    }

    func testRepositoryPullRunnerReturnsUpdatedAndUpToDate() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let newCommit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        fixture.repository.pullPlanResult = PullPlan(
            action: .fastForward,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: newCommit,
            hasLocalChanges: false,
            aheadBy: 0,
            behindBy: 1
        )
        fixture.repository.pullResult = .success(LocalPullResult(updated: true, newCommitSHA: newCommit))

        let updated = await RepositoryPullRunner().run(repository: fixture.repository, credentials: "")
        XCTAssertEqual(updated, .updated(branch: "main", commitSHA: newCommit))

        fixture.repository.pullPlanResult = PullPlan(
            action: .upToDate,
            branch: "main",
            localCommitSHA: newCommit,
            remoteCommitSHA: newCommit,
            hasLocalChanges: false,
            aheadBy: 0,
            behindBy: 0
        )
        fixture.repository.pullResult = .success(LocalPullResult(updated: false, newCommitSHA: newCommit))
        let current = await RepositoryPullRunner().run(repository: fixture.repository, credentials: "")
        XCTAssertEqual(current, .upToDate(branch: "main", commitSHA: newCommit))
    }

    func testRepositoryPullRunnerTreatsCancellationAsANonSuccessOutcome() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let errors: [Error] = [CancellationError(), URLError(.cancelled)]
        for error in errors {
            fixture.repository.executePullOnlyResult = .failure(error)
            let result = await RepositoryPullRunner().run(repository: fixture.repository, credentials: "")
            XCTAssertEqual(result, .cancelled)
            XCTAssertFalse(result.completedWithoutAttention)
            XCTAssertNil(result.newCommitSHA)
        }

        let reconciliation = RepositoryReconciliationResult.pullOnly(.cancelled)
        XCTAssertEqual(reconciliation.outcome, .blocked, "Interruption must stop automation without misclassifying it as a Git failure")
        XCTAssertFalse(reconciliation.isFailure)
        XCTAssertFalse(reconciliation.didTransferData)
        XCTAssertNil(reconciliation.push, "Automation must not continue to push after a cancelled pull")
        XCTAssertFalse(reconciliation.retainsCompletedWorkOnCancellation)
        XCTAssertEqual(reconciliation.message, RepositoryPullResult.cancellationMessage)
    }

    func testRepositoryPullRunnerReturnsNewSHAWithPostUpdateAttention() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let newCommit = "abababababababababababababababababababab"
        let attention = PullPostUpdateAttention.lfsHydrationBlockedByLocalChanges(path: "Manual.pdf")
        fixture.repository.pullPlanResult = PullPlan(
            action: .fastForward,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: newCommit,
            hasLocalChanges: false,
            aheadBy: 0,
            behindBy: 1
        )
        fixture.repository.pullResult = .success(LocalPullResult(
            updated: true,
            newCommitSHA: newCommit,
            attention: attention
        ))

        let result = await RepositoryPullRunner().run(repository: fixture.repository, credentials: "")

        XCTAssertEqual(
            result,
            .updatedWithAttention(branch: "main", commitSHA: newCommit, attention: attention)
        )
        XCTAssertFalse(result.completedWithoutAttention)

        for additionalAttention in [
            PullPostUpdateAttention.lfsHydrationFailed(message: "quota"),
            .checkoutIncomplete(message: "Note.md changed during checkout"),
            .lfsAuthenticationOrTrustRequired(message: "trust required"),
            .cancelledAfterUpdate,
        ] {
            fixture.repository.pullResult = .success(LocalPullResult(
                updated: true,
                newCommitSHA: newCommit,
                attention: additionalAttention
            ))
            let additional = await RepositoryPullRunner().run(repository: fixture.repository, credentials: "")
            XCTAssertEqual(
                additional,
                .updatedWithAttention(branch: "main", commitSHA: newCommit, attention: additionalAttention)
            )
            XCTAssertFalse(additional.completedWithoutAttention)
        }
    }

    func testReconciliationCancellationBeforeLeaseDoesNotPushOrExposeRawError() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }
        let serialized = SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL)
        let gate = AsyncGate()
        let task = Task {
            await gate.wait()
            return await RepositoryReconciliationRunner().run(
                serialized: serialized, repo: fixture.repoConfig, credentials: "", expectedBranch: "main",
                allowsPull: true, allowsPush: true
            )
        }
        task.cancel()
        await gate.open()
        let result = await task.value
        XCTAssertEqual(result.pull, .cancelled)
        XCTAssertEqual(result.outcome, .blocked)
        XCTAssertEqual(result.message, RepositoryPullResult.cancellationMessage)
        XCTAssertNil(result.push)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 0)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testAppStateCancellationAfterUpdateRetainsSHAAndAttention() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let newCommit = String(repeating: "c", count: 40)
        let plan = PullPlan(action: .fastForward, branch: "main", localCommitSHA: fixture.repoConfig.gitState.commitSHA,
                            remoteCommitSHA: newCommit, hasLocalChanges: false, aheadBy: 0, behindBy: 1)
        fixture.repository.executePullOnlyResult = .success(.init(plan: plan, pullResult: .init(
            updated: true, newCommitSHA: newCommit, attention: .cancelledAfterUpdate
        )))
        let gate = AsyncGate()
        let started = expectation(description: "pull execution started")
        fixture.repository.executePullOnlyGate = gate
        fixture.repository.executePullOnlyStarted = { started.fulfill() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let task = Task { await state.pullOnly(repoID: fixture.repoConfig.id, showsProgressDelay: false) }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        await gate.open()
        let result = await task.value

        XCTAssertEqual(result, .updatedWithAttention(branch: "main", commitSHA: newCommit, attention: .cancelledAfterUpdate))
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.gitState.commitSHA, newCommit)
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.gitState.lastSyncDate, fixture.repoConfig.gitState.lastSyncDate)
        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .lfsHydrationBlocked)
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
        XCTAssertNil(state.lastError)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 1)
    }

    @MainActor
    func testAppStatePersistsNewSHAWhileSurfacingPostUpdateAttention() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let newCommit = "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd"
        fixture.repository.pullPlanResult = PullPlan(
            action: .fastForward,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: newCommit,
            hasLocalChanges: false,
            aheadBy: 0,
            behindBy: 1
        )
        fixture.repository.pullResult = .success(LocalPullResult(
            updated: true,
            newCommitSHA: newCommit,
            attention: .lfsHydrationBlockedByLocalChanges(path: "Manual.pdf")
        ))
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]

        let result = await state.pullOnly(repoID: fixture.repoConfig.id, showsProgressDelay: false)

        guard case .updatedWithAttention(_, let persistedSHA, _) = result else {
            return XCTFail("Expected updated-with-attention, got \(result)")
        }
        XCTAssertEqual(persistedSHA, newCommit)
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.gitState.commitSHA, newCommit)
        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .lfsHydrationBlocked)
        XCTAssertEqual(state.syncProgress, String(localized: "Pull updated Git, but Git LFS needs attention"))
        XCTAssertEqual(
            state.pullOutcomeByRepo[fixture.repoConfig.id]?.message,
            PullPostUpdateAttention.lfsHydrationBlockedByLocalChanges(path: "Manual.pdf").localizedDescription
        )
        XCTAssertFalse(result.completedWithoutAttention)
    }

    @MainActor
    func testAppStateIncompleteMarkdownCheckoutUsesCheckoutAttentionAndRetainsCompletedWork() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let newCommit = "efefefefefefefefefefefefefefefefefefefef"
        let attention = PullPostUpdateAttention.checkoutIncomplete(message: "Inbox.md changed during checkout")
        fixture.repository.pullPlanResult = PullPlan(
            action: .fastForward,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: newCommit,
            hasLocalChanges: false,
            aheadBy: 0,
            behindBy: 1
        )
        fixture.repository.pullResult = .success(LocalPullResult(
            updated: true,
            newCommitSHA: newCommit,
            attention: attention
        ))
        // This fixture contains ordinary Markdown and no LFS attributes. The
        // native final-checkout-write test covers the underlying SAFE checkout;
        // here we inject its result to exercise the foreground presentation seam.
        let noteURL = fixture.rootURL.appendingPathComponent("Inbox.md")
        try "concurrent local edit\n".write(to: noteURL, atomically: true, encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.rootURL.appendingPathComponent(".gitattributes").path))
        let reposURL = fixture.rootURL.appendingPathComponent("repos.json")
        let state = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            reposFileURL: reposURL,
            loadPersistedState: false
        )
        state.repos = [fixture.repoConfig]

        let result = await state.pullOnly(repoID: fixture.repoConfig.id, showsProgressDelay: false)

        XCTAssertEqual(result, .updatedWithAttention(branch: "main", commitSHA: newCommit, attention: attention))
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.gitState.commitSHA, newCommit)
        let persistedRepo = try XCTUnwrap(RepoPersistenceStore.shared.loadStrict(from: reposURL).first)
        XCTAssertEqual(persistedRepo.gitState.commitSHA, newCommit)
        XCTAssertEqual(persistedRepo.gitState.lastSyncDate, fixture.repoConfig.gitState.lastSyncDate)
        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .checkoutIncomplete)
        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.message, attention.localizedDescription)
        XCTAssertEqual(state.syncProgress, String(localized: "Pull updated Git, but working tree checkout needs attention"))
        XCTAssertFalse(result.completedWithoutAttention)
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "concurrent local edit\n")
        let callback = CallbackURLHandler.mapPullResult(result)
        XCTAssertEqual(callback.params, ["sha": newCommit, "updated": "true"])
        XCTAssertEqual(callback.errorMessage, attention.localizedDescription)

        // Legacy foreground callers still treat post-update attention as a
        // completed classification, rather than losing the advanced SHA.
        let completed = await state.pull(repoID: fixture.repoConfig.id, showsProgressDelay: false)
        XCTAssertTrue(completed)
        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .checkoutIncomplete)
    }

    @MainActor
    func testAppStateSkipsPullStateWriteWhenRepositoryRemovedDuringAwait() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        let newCommit = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        fixture.repository.pullPlanResult = PullPlan(action: .fastForward, branch: "main", localCommitSHA: fixture.repoConfig.gitState.commitSHA, remoteCommitSHA: newCommit, hasLocalChanges: false, aheadBy: 0, behindBy: 1)
        fixture.repository.pullResult = .success(LocalPullResult(updated: true, newCommitSHA: newCommit))
        fixture.repository.executePullOnlyGate = gate
        let other = RepoConfig(repoURL: "other/repo", branch: "main", authorName: "Other", authorEmail: "other@example.com", vaultFolderName: "other")
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig, other]

        let pull = Task { await state.pullOnly(repoID: fixture.repoConfig.id, showsProgressDelay: false) }
        try await Task.sleep(for: .milliseconds(20))
        state.repos.removeAll { $0.id == fixture.repoConfig.id }
        await gate.open()
        _ = await pull.value

        XCTAssertEqual(state.repos.map(\.id), [other.id])
        XCTAssertEqual(state.repos.first?.gitState.commitSHA, other.gitState.commitSHA)
    }

    @MainActor
    func testAppStateSkipsConfigurationWriteWhenRepositoryRemovedDuringRemoteUpdate() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        fixture.repository.setRemoteURLGate = gate
        let other = RepoConfig(
            repoURL: "other/repo",
            branch: "main",
            authorName: "Other",
            authorEmail: "other@example.com",
            vaultFolderName: "other"
        )
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig, other]

        let save = Task {
            await state.saveRepoConfiguration(
                id: fixture.repoConfig.id,
                repoURL: "changed/repo",
                branch: "notes",
                authorName: "Changed",
                authorEmail: "changed@example.com",
                authMethod: .none,
                credentials: .none
            )
        }
        try await Task.sleep(for: .milliseconds(20))
        state.repos.removeAll { $0.id == fixture.repoConfig.id }
        await gate.open()

        let saved = await save.value
        XCTAssertFalse(saved)
        XCTAssertEqual(state.repos, [other])
    }

    func testSerializedGitRepositorySerializesIndependentWrappersForSamePath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("serialization-\(UUID())")
        let probe = SerializationProbeRepository()
        let first = SerializedGitRepository(base: probe, localURL: root)
        let second = SerializedGitRepository(base: probe, localURL: root)

        async let a: Void = first.stageAll()
        async let b: Void = second.stageAll()
        _ = try await (a, b)

        XCTAssertEqual(probe.maximumConcurrentOperations, 1)
        XCTAssertEqual(probe.completedOperations, 2)
    }

    @MainActor
    func testIndexLockProbeSkipsWhileOperationHoldsRepositoryAndRunsOnceIdle() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        let vault = fixture.repoConfig.defaultVaultURL
        let gitDir = vault.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        defer { fixture.cleanup(); try? FileManager.default.removeItem(at: vault) }
        let lock = gitDir.appendingPathComponent("index.lock")
        try Data().write(to: lock)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: lock.path)

        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let id = fixture.repoConfig.id
        let gate = AsyncGate()
        let serialized = try state.serializedRepository(repoID: id)
        // A running clone, simulated by a lease that stays open.
        let clone = Task { try await serialized.withLease { _ in await gate.wait() } }
        while !(await RepositoryOperationCoordinator.shared.isBusy(at: vault)) { try await Task.sleep(for: .milliseconds(5)) }

        await state.refreshIndexLockStatus(repoID: id)
        XCTAssertNil(state.indexLockByRepo[id], "A lock held by a running operation must not offer Remove Lock")
        let queued = await RepositoryOperationCoordinator.shared.queuedOperationCount(at: vault)
        XCTAssertEqual(queued, 0, "The probe must skip, not queue behind the clone")

        await gate.open()
        try await clone.value
        await state.refreshIndexLockStatus(repoID: id)
        XCTAssertNotNil(state.indexLockByRepo[id], "Once idle, a leftover lock is reported")
        let busy = await RepositoryOperationCoordinator.shared.isBusy(at: vault)
        XCTAssertFalse(busy)
    }

    @MainActor
    func testDetectChangesIsSkippedWhileCloneRunsAndResumesAfterwards() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        fixture.repository.cloneGate = gate
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let id = fixture.repoConfig.id
        defer { try? FileManager.default.removeItem(at: fixture.repoConfig.defaultVaultURL) }

        let clone = Task { @MainActor in await state.clone(repoID: id) }
        await waitUntil { fixture.repository.cloneStarted }
        XCTAssertTrue(state.cloneInFlightRepoIDs.contains(id))

        state.detectChanges(repoID: id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.repository.repoInfoCallCount, 0, "No status scan may start during a clone")

        await gate.open()
        await clone.value
        XCTAssertFalse(state.cloneInFlightRepoIDs.contains(id))
        let before = fixture.repository.repoInfoCallCount
        state.detectChanges(repoID: id)
        await waitUntil { fixture.repository.repoInfoCallCount > before }
        XCTAssertGreaterThan(fixture.repository.repoInfoCallCount, before, "Status scans resume after the clone")
    }

    @MainActor
    func testCloneInFlightMarkerClearsWhenCloneFails() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup(); try? FileManager.default.removeItem(at: fixture.repoConfig.defaultVaultURL) }
        fixture.repository.cloneResults = [.failure(LocalGitError.cloneFailed("boom"))]
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        await state.clone(repoID: fixture.repoConfig.id)
        XCTAssertTrue(state.cloneInFlightRepoIDs.isEmpty)
    }

    func testRepositoryCoordinatorIfIdleSkipsWhileLeaseHeldAndNeverQueues() async throws {
        let coordinator = RepositoryOperationCoordinator()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("idle-\(UUID())")
        let gate = AsyncGate()
        let holder = Task {
            try await coordinator.withRepository(at: root) { await gate.wait() }
        }
        while !(await coordinator.isBusy(at: root)) { try await Task.sleep(for: .milliseconds(5)) }

        let events = EventRecorder()
        let skipped: Int? = try await coordinator.withRepositoryIfIdle(at: root) { await events.append("probe"); return 1 }
        XCTAssertNil(skipped)
        let recorded = await events.values()
        XCTAssertEqual(recorded, [])
        let queued = await coordinator.queuedOperationCount(at: root)
        XCTAssertEqual(queued, 0)

        await gate.open()
        try await holder.value
        let ran: Int? = try await coordinator.withRepositoryIfIdle(at: root) { 2 }
        XCTAssertEqual(ran, 2)
        let busy = await coordinator.isBusy(at: root)
        XCTAssertFalse(busy)
    }

    func testRepositoryCoordinatorEscapingChildCannotInheritReleasedLease() async throws {
        let coordinator = RepositoryOperationCoordinator()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lease-\(UUID())")
        let childGate = AsyncGate()
        let secondGate = AsyncGate()
        let events = EventRecorder()
        var child: Task<Void, Error>?

        try await coordinator.withRepository(at: root) {
            child = Task {
                await childGate.wait()
                try await coordinator.withRepository(at: root) {
                    await events.append("child")
                }
            }
        }
        let second = Task {
            try await coordinator.withRepository(at: root) {
                await events.append("second-start")
                await secondGate.wait()
                await events.append("second-end")
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        await childGate.open()
        try await Task.sleep(for: .milliseconds(20))
        let whileSecondHeld = await events.values()
        XCTAssertEqual(whileSecondHeld, ["second-start"])
        await secondGate.open()
        try await second.value
        try await child?.value
        let completed = await events.values()
        XCTAssertEqual(completed, ["second-start", "second-end", "child"])
    }

    func testEditorRenameMutationRejectsTraversalAndInvalidNamesWithoutChangingBytes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("note.md")
        let bytes = Data("original".utf8)
        try bytes.write(to: source)
        for name in ["../escape.md", "sub/note.md", "/absolute.md", ".", "..", "", "a\\b.md", "a:b.md", "a\nb.md", "a\u{0}b.md", String(repeating: "é", count: 128)] {
            XCTAssertThrowsError(try RepositoryFileRename.rename(source, to: name, in: root, expected: bytes), name)
            XCTAssertEqual(try Data(contentsOf: source), bytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["note.md"])
        }
    }

    func testEditorRenameMutationRejectsCollisionAndStaleBytesThenAcceptsUnicode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("note.md")
        let other = root.appendingPathComponent("other.md")
        let bytes = Data("original".utf8)
        try bytes.write(to: source)
        try Data("other".utf8).write(to: other)
        XCTAssertThrowsError(try RepositoryFileRename.rename(source, to: "other.md", in: root, expected: bytes))
        XCTAssertEqual(try Data(contentsOf: other), Data("other".utf8))
        XCTAssertThrowsError(try RepositoryFileRename.rename(source, to: "valid.md", in: root, expected: Data("stale".utf8)))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        let renamed = try RepositoryFileRename.rename(source, to: "مرحبا 🌱.md", in: root, expected: bytes)
        XCTAssertEqual(renamed.lastPathComponent, "مرحبا 🌱.md")
        XCTAssertEqual(try Data(contentsOf: renamed), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testEditorRenameMutationRejectsSourceReachedThroughEscapingSymlink() throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = container.appendingPathComponent("vault", isDirectory: true)
        let outside = container.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let bytes = Data("outside".utf8)
        let source = outside.appendingPathComponent("note.md")
        try bytes.write(to: source)
        XCTAssertThrowsError(try RepositoryFileRename.rename(link.appendingPathComponent("note.md"), to: "moved.md", in: root, expected: bytes))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("moved.md").path))
    }

    func testCoordinatedFileMutationRejectsStaleSnapshotAndCleansTemporaryFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-CoordinatedSave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("note.md")
        let loaded = Data("loaded\n".utf8)
        let external = Data("external\n".utf8)
        try external.write(to: fileURL)

        XCTAssertThrowsError(
            try CoordinatedFileMutation.replace(
                itemAt: fileURL,
                expected: .bytes(loaded),
                with: Data("editor\n".utf8),
                temporaryPrefix: ".syncmd-editor-"
            )
        ) { error in
            XCTAssertEqual(error as? CoordinatedFileMutationError, .destinationChanged(fileURL.path))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), external)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(".syncmd-editor-") })
    }

    func testCoordinatedFileMutationSuccessfulSaveReplacesBytesAndCleansTemporaryFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-CoordinatedSuccess-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("note.md")
        let loaded = Data("loaded\n".utf8)
        let saved = Data("saved\n".utf8)
        try loaded.write(to: fileURL)

        try CoordinatedFileMutation.replace(
            itemAt: fileURL,
            expected: .bytes(loaded),
            with: saved,
            temporaryPrefix: ".syncmd-editor-"
        )

        XCTAssertEqual(try Data(contentsOf: fileURL), saved)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(".syncmd-editor-") })
    }

    func testCoordinatedFileMutationWaitsForRepositoryLeaseThenRechecksSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-CoordinatedLease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("note.md")
        let loaded = Data("loaded\n".utf8)
        let external = Data("external\n".utf8)
        try loaded.write(to: fileURL)
        let coordinator = RepositoryOperationCoordinator()
        let gate = AsyncGate()
        let holder = Task {
            try await coordinator.withRepository(at: directory) { await gate.wait() }
        }
        try await Task.sleep(for: .milliseconds(20))
        let save = Task {
            try await coordinator.withRepository(at: directory) {
                try CoordinatedFileMutation.replace(
                    itemAt: fileURL,
                    expected: .bytes(loaded),
                    with: Data("editor\n".utf8),
                    temporaryPrefix: ".syncmd-editor-"
                )
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        try external.write(to: fileURL)
        await gate.open()
        try await holder.value

        do {
            try await save.value
            XCTFail("Expected queued save to reject the stale snapshot")
        } catch let error as CoordinatedFileMutationError {
            XCTAssertEqual(error, .destinationChanged(fileURL.path))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), external)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(".syncmd-editor-") })
    }

    func testRepositoryCoordinatorCanceledQueuedWaiterNeverExecutes() async throws {
        let coordinator = RepositoryOperationCoordinator()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cancel-lease-\(UUID())")
        let gate = AsyncGate()
        let events = EventRecorder()
        let holder = Task {
            try await coordinator.withRepository(at: root) {
                await events.append("holder")
                await gate.wait()
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        let canceled = Task {
            try await coordinator.withRepository(at: root) {
                await events.append("canceled-ran")
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        canceled.cancel()
        do {
            try await canceled.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        await gate.open()
        try await holder.value
        let recordedEvents = await events.values()
        XCTAssertFalse(recordedEvents.contains("canceled-ran"))
    }

    @MainActor
    func testManagedRepositoryRemovalWaitsForRepositoryLeaseBeforeDeletingFiles() async throws {
        let coordinator = RepositoryOperationCoordinator()
        let state = AppState(gitRepositoryFactory: { _ in
            FakeGitRepository(repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: "a", changeCount: 0))
        }, loadPersistedState: false)
        let repo = RepoConfig(
            repoURL: "owner/removal-race", branch: "main", authorName: "Test",
            authorEmail: "test@example.com", vaultFolderName: "removal-\(UUID().uuidString)"
        )
        state.repos = [repo]
        var cancellationRequested = false
        state.assistRepositoryRemovalHandler = { _ in cancellationRequested = true }
        let vaultURL = try XCTUnwrap(state.vaultURL(for: repo.id))
        try FileManager.default.createDirectory(at: vaultURL, withIntermediateDirectories: true)
        try Data("keep until lease releases".utf8).write(to: vaultURL.appendingPathComponent("Note.md"))
        let gate = AsyncGate()
        let holderStarted = expectation(description: "lease holder started")
        let holder = Task {
            try await coordinator.withRepository(at: vaultURL) {
                holderStarted.fulfill()
                await gate.wait()
            }
        }
        await fulfillment(of: [holderStarted], timeout: 2)

        let removal = Task { @MainActor in
            await state.removeRepo(id: repo.id, deleteLocalFiles: true, operationCoordinator: coordinator)
        }
        while await coordinator.queuedOperationCount(at: vaultURL) == 0 { await Task.yield() }
        XCTAssertTrue(cancellationRequested, "Coordinator cancellation callback must run before waiting for deletion lease")
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultURL.path))
        XCTAssertNotNil(state.repo(id: repo.id))

        await gate.open()
        try await holder.value
        await removal.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: vaultURL.path))
        XCTAssertNil(state.repo(id: repo.id))
    }

    func testRepoPersistenceStoreMergesIndependentRepositoryChanges() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("repos-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RepoPersistenceStore()
        let first = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")
        let second = RepoConfig(repoURL: "two/repo", branch: "main", authorName: "Two", authorEmail: "two@example.com", vaultFolderName: "two")
        try store.replaceAll([first, second], at: fileURL)

        var updatedFirst = first
        updatedFirst.authorName = "Updated One"
        var updatedSecond = second
        updatedSecond.branch = "notes"
        _ = try store.apply([.update(original: first, modified: updatedFirst)], to: fileURL)
        _ = try store.apply([.update(original: second, modified: updatedSecond)], to: fileURL)

        let persisted = store.load(from: fileURL)
        XCTAssertEqual(persisted.first(where: { $0.id == first.id })?.authorName, "Updated One")
        XCTAssertEqual(persisted.first(where: { $0.id == second.id })?.branch, "notes")
    }

    func testRepoPersistenceStoreMergesSeparateFieldsOnSameRepository() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("same-repo-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RepoPersistenceStore()
        let original = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")
        try store.replaceAll([original], at: fileURL)

        var authorChange = original
        authorChange.authorName = "Updated"
        var branchChange = original
        branchChange.branch = "notes"
        _ = try store.apply([.update(original: original, modified: authorChange)], to: fileURL)
        _ = try store.apply([.update(original: original, modified: branchChange)], to: fileURL)

        let persisted = try store.loadStrict(from: fileURL)
        XCTAssertEqual(persisted.first?.authorName, "Updated")
        XCTAssertEqual(persisted.first?.branch, "notes")
    }

    func testRepoPersistenceStoreMergesSeparateGitStateFields() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("git-state-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RepoPersistenceStore()
        let original = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")
        try store.replaceAll([original], at: fileURL)
        var commitChange = original
        commitChange.gitState.commitSHA = "abc"
        var branchChange = original
        branchChange.gitState.branch = "notes"
        _ = try store.apply([.update(original: original, modified: commitChange)], to: fileURL)
        _ = try store.apply([.update(original: original, modified: branchChange)], to: fileURL)
        let persisted = try XCTUnwrap(store.loadStrict(from: fileURL).first)
        XCTAssertEqual(persisted.gitState.commitSHA, "abc")
        XCTAssertEqual(persisted.gitState.branch, "notes")
    }

    func testRepoPersistenceStoreRejectsStaleUpdateAfterDelete() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("deleted-repo-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RepoPersistenceStore()
        let original = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")
        try store.replaceAll([original], at: fileURL)
        _ = try store.apply([.remove(original: original)], to: fileURL)
        var stale = original
        stale.authorName = "Restored"
        XCTAssertThrowsError(try store.apply([.update(original: original, modified: stale)], to: fileURL)) { error in
            guard case RepoPersistenceStore.StoreError.staleUpdateAfterDeletion(original.id) = error else {
                return XCTFail("Expected stale update error, got \(error)")
            }
        }
    }

    func testRepoPersistenceStorePreservesMalformedExistingFile() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("malformed-repos-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let malformed = Data("{not-json".utf8)
        try malformed.write(to: fileURL)
        let store = RepoPersistenceStore()
        let repo = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")

        XCTAssertThrowsError(try store.apply([.add(repo)], to: fileURL))
        XCTAssertEqual(try Data(contentsOf: fileURL), malformed)
    }

    @MainActor
    func testIndependentAppStatesMergeRepositoryChangesWithoutDeletingConcurrentRecords() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("app-state-repos-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let firstRepo = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")
        let secondRepo = RepoConfig(repoURL: "two/repo", branch: "main", authorName: "Two", authorEmail: "two@example.com", vaultFolderName: "two")
        let store = RepoPersistenceStore()
        try store.replaceAll([firstRepo], at: fileURL)

        let firstState = AppState(repoPersistenceStore: store, reposFileURL: fileURL, loadPersistedState: true)
        let secondState = AppState(repoPersistenceStore: store, reposFileURL: fileURL, loadPersistedState: true)
        firstState.addRepo(secondRepo)
        secondState.updateRepo(id: firstRepo.id) { $0.authorName = "Updated One" }

        let persisted = store.load(from: fileURL)
        XCTAssertEqual(persisted.count, 2)
        XCTAssertEqual(persisted.first(where: { $0.id == firstRepo.id })?.authorName, "Updated One")
        XCTAssertEqual(persisted.first(where: { $0.id == secondRepo.id })?.vaultFolderName, "two")
    }

    func testKeychainCredentialsUseAfterFirstUnlockDeviceOnlyAccessibility() throws {
        XCTAssertEqual(KeychainService.credentialAccessibility as String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        let first = "test-keychain-\(UUID().uuidString)"
        let second = "test-keychain-\(UUID().uuidString)"
        defer { KeychainService.delete(key: first); KeychainService.delete(key: second) }

        func addLockedKey(_ key: String) {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: KeychainService.service,
                kSecAttrAccount as String: key,
                kSecValueData as String: Data("secret".utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            ]
            XCTAssertEqual(SecItemAdd(query as CFDictionary, nil), errSecSuccess)
        }
        addLockedKey(first)
        let defaults = UserDefaults(suiteName: "keychain-test-\(UUID().uuidString)")!
        defaults.set(true, forKey: KeychainService.accessibilityMigrationDefaultsKey)
        KeychainService.migrateKnownGitCredentialsIfNeeded(keys: [first], defaults: defaults)
        KeychainService.migrateKnownGitCredentialsIfNeeded(keys: [first], defaults: defaults)
        XCTAssertEqual(KeychainService.attributes(key: first)?[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)

        addLockedKey(second)
        KeychainService.migrateKnownGitCredentialsIfNeeded(keys: [second], defaults: defaults)
        XCTAssertEqual(KeychainService.attributes(key: second)?[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    func testPrivacyManifestCoversSetupCountsAndAssistWithoutTracking() throws {
        let manifestURL = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let manifest = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: manifestURL),
            options: [],
            format: nil
        ) as? [String: Any])
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual(manifest["NSPrivacyTrackingDomains"] as? [String], [])

        let collected = try XCTUnwrap(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let purposes = Dictionary(uniqueKeysWithValues: try collected.map { entry -> (String, Set<String>) in
            let type = try XCTUnwrap(entry["NSPrivacyCollectedDataType"] as? String)
            // Anonymous setup counts (docs/analytics/app-milestones.md) are the
            // only data not linked to the person.
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool,
                           type != "NSPrivacyCollectedDataTypeProductInteraction", type)
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
            return (type, Set(try XCTUnwrap(entry["NSPrivacyCollectedDataTypePurposes"] as? [String])))
        })
        XCTAssertEqual(Set(purposes.keys), [
            "NSPrivacyCollectedDataTypeDeviceID",
            "NSPrivacyCollectedDataTypeProductInteraction",
            "NSPrivacyCollectedDataTypePurchaseHistory",
            "NSPrivacyCollectedDataTypeUserID",
            "NSPrivacyCollectedDataTypeOtherUserContent",
            "NSPrivacyCollectedDataTypeOtherDiagnosticData"
        ])
        XCTAssertEqual(purposes["NSPrivacyCollectedDataTypeDeviceID"], [
            "NSPrivacyCollectedDataTypePurposeAppFunctionality"
        ])
        XCTAssertEqual(purposes["NSPrivacyCollectedDataTypeProductInteraction"], [
            "NSPrivacyCollectedDataTypePurposeAnalytics"
        ])
        XCTAssertEqual(purposes["NSPrivacyCollectedDataTypePurchaseHistory"], [
            "NSPrivacyCollectedDataTypePurposeAppFunctionality"
        ])
        XCTAssertEqual(purposes["NSPrivacyCollectedDataTypeUserID"], [
            "NSPrivacyCollectedDataTypePurposeAppFunctionality"
        ])
        XCTAssertEqual(purposes["NSPrivacyCollectedDataTypeOtherUserContent"], [
            "NSPrivacyCollectedDataTypePurposeAppFunctionality"
        ])
        XCTAssertEqual(purposes["NSPrivacyCollectedDataTypeOtherDiagnosticData"], [
            "NSPrivacyCollectedDataTypePurposeAppFunctionality"
        ])

        let accessed = try XCTUnwrap(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let reasons = Dictionary(uniqueKeysWithValues: try accessed.map { entry -> (String, Set<String>) in
            let type = try XCTUnwrap(entry["NSPrivacyAccessedAPIType"] as? String)
            return (type, Set(try XCTUnwrap(entry["NSPrivacyAccessedAPITypeReasons"] as? [String])))
        })
        XCTAssertEqual(reasons, [
            "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1", "1C8F.1"],
            "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1", "3B52.1"]
        ])
    }

    func testPrivacyRequestDraftUsesPrivateAddressAndNoIdentifier() throws {
        let url = try XCTUnwrap(FeedbackHelper.privacyRequestMailtoURL())
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "mailto")
        XCTAssertEqual(components.path, FeedbackHelper.supportEmail)
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "subject" })?.value,
                       "GitSync.md Privacy & Data Request")
        let body = try XCTUnwrap(components.queryItems?.first(where: { $0.name == "body" })?.value)
        XCTAssertTrue(body.contains("Request type"))
        // Setup counts are anonymous and the retired funnel's installation ID
        // is deleted on upgrade, so the draft carries no identifier.
        XCTAssertFalse(body.localizedCaseInsensitiveContains("installation"))
    }

    func testPremiumReleaseConfigurationAndBackgroundCapabilities() throws {
        let info = Bundle.main.infoDictionary ?? [:]
        // `fetch` and `processing` back the discretionary scheduler. The
        // separately opted-in Push Sync path adds `remote-notification` so a
        // visible alert can also request a headless targeted reconciliation.
        XCTAssertEqual(
            info["UIBackgroundModes"] as? [String],
            ["fetch", "processing", "remote-notification"]
        )
        XCTAssertEqual(
            info["BGTaskSchedulerPermittedIdentifiers"] as? [String],
            SystemPremiumBackgroundProcessingScheduler.permittedIdentifiers
        )
        XCTAssertNil(info["PREMIUM_RELAY_BASE_URL"], "The relay configuration key is retired")

        let projectURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sync.md.xcodeproj/project.pbxproj")
        let project = try String(contentsOf: projectURL, encoding: .utf8)
        // Background Sync still runs entirely on-device; the push environment
        // is configured through Sync_md.entitlements (below), not the project
        // file, for push-initiated sync notifications.
        XCTAssertFalse(
            project.contains("APS_ENVIRONMENT"),
            "The APNs environment must be declared in the entitlements file, not the project file"
        )
        XCTAssertFalse(
            project.contains("PREMIUM_RELAY_BASE_URL"),
            "No relay endpoint is configured in any build"
        )
        XCTAssertEqual(
            project.components(separatedBy: "CODE_SIGN_ENTITLEMENTS = Sync.md/Sync_md.entitlements;").count - 1
                + project.components(separatedBy: "\"CODE_SIGN_ENTITLEMENTS\" = \"Sync.md/Sync_md.entitlements\";").count - 1,
            2
        )

        let entitlementsURL = projectURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sync.md/Sync_md.entitlements")
        let entitlements = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: entitlementsURL),
            options: [],
            format: nil
        ) as? [String: Any])
        // Intentional since b911f13 (push-initiated sync): the aps-environment
        // entitlement lets push-worker APNs notifications surface "tap to sync"
        // prompts. Background Sync itself remains entirely on-device.
        // The App Group shares a vault status snapshot with the widgets.
        XCTAssertEqual(
            Set(entitlements.keys),
            ["aps-environment", "com.apple.security.application-groups"],
            "Only the push and widget App Group entitlements are intentional; no others should accumulate"
        )
        XCTAssertEqual(entitlements["aps-environment"] as? String, "development")
        XCTAssertEqual(
            entitlements["com.apple.security.application-groups"] as? [String],
            ["group.bontecou.Sync-md"]
        )
    }

    func testRepoConfigLegacyDecodeDefaultsAssistDisabled() throws {
        let repo = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(repo)) as? [String: Any])
        json.removeValue(forKey: "assist")
        let decoded = try JSONDecoder().decode(RepoConfig.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.assist, .disabled)
        XCTAssertFalse(decoded.assist.enabled)
    }

    // MARK: - Repository Discovery

    private func makeScanFixture() throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("SyncMD-Scan-\(UUID().uuidString)", isDirectory: true)

        func mkdir(_ relativePath: String) throws -> URL {
            let url = root.appendingPathComponent(relativePath, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        // Plain repository with a readable origin remote.
        let alpha = try mkdir("alpha/.git")
        let config = """
        [remote "origin"]
        \turl = https://github.com/owner/alpha.git
        \tfetch = +refs/heads/*:refs/remotes/origin/*

        [branch "main"]
        \tremote = origin
        """
        try config.write(to: alpha.appendingPathComponent("config"), atomically: true, encoding: .utf8)

        // Repository nested several levels below the root, without a remote.
        try mkdir("nested/deep/beta/.git")

        // Nested working copy inside an already-discovered repository.
        try mkdir("alpha/inner/.git")

        // Repository hidden inside a dependency tree.
        try mkdir("site/node_modules/pkg/.git")

        // Working copy below a dot directory.
        try mkdir(".secret/repo/.git")

        // Worktree-style repository whose `.git` is a file, not a directory.
        let fileGit = try mkdir("filegit")
        try "gitdir: ../elsewhere\n".write(
            to: fileGit.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )

        // Plain directory that is not a repository at all.
        try mkdir("not-a-repo")

        return root
    }

    func testDiscoveryReadsOriginFromLinkedWorktreeCommonConfig() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DiscoveryWorktree-\(UUID())")
        let source = root.appendingPathComponent("source")
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, source.path, 0), 0)
        defer { git_repository_free(repo) }
        let remoteURL = "https://example.invalid/qa/worktree.git"
        var remote: OpaquePointer?
        XCTAssertEqual(git_remote_create(&remote, repo, "origin", remoteURL), 0)
        git_remote_free(remote)
        try "base\n".write(to: source.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let service = LocalGitService(localURL: source)
        try await service.stage(path: "README.md")
        // Create a real local commit without attempting a network push.
        var index: OpaquePointer?
        XCTAssertEqual(git_repository_index(&index, repo), 0)
        defer { git_index_free(index) }
        var treeOID = git_oid()
        XCTAssertEqual(git_index_write_tree(&treeOID, index), 0)
        var tree: OpaquePointer?
        XCTAssertEqual(git_tree_lookup(&tree, repo, &treeOID), 0)
        defer { git_tree_free(tree) }
        var signature: UnsafeMutablePointer<git_signature>?
        XCTAssertEqual(git_signature_now(&signature, "QA", "qa@example.invalid"), 0)
        defer { git_signature_free(signature) }
        var commitOID = git_oid()
        XCTAssertEqual(git_commit_create(&commitOID, repo, "HEAD", signature, signature, nil, "Base", tree, 0, nil), 0)
        var worktree: OpaquePointer?
        XCTAssertEqual(git_worktree_add(&worktree, repo, "qa-linked", linked.path, nil), 0)
        defer { git_worktree_free(worktree) }
        XCTAssertEqual(AppState.readGitRemoteURL(at: linked), remoteURL)
        let found = GitRepoScanner.discoverRepositories(root: root)
        XCTAssertEqual(found.first { $0.name == "linked" }?.remoteURL, remoteURL)
        XCTAssertEqual(AppState.readGitRemoteURL(at: source), remoteURL)
        XCTAssertNil(AppState.readGitRemoteURL(at: root))
    }

    func testGitRepoScannerFindsWorkingCopiesWithRelativePathsAndRemotes() throws {
        let root = try makeScanFixture()
        defer { try? FileManager.default.removeItem(at: root) }

        let results = GitRepoScanner.discoverRepositories(root: root)

        XCTAssertEqual(Set(results.map(\.relativePath)), ["alpha", "nested/deep/beta", "filegit"])

        let alpha = try XCTUnwrap(results.first { $0.relativePath == "alpha" })
        XCTAssertEqual(alpha.remoteURL, "https://github.com/owner/alpha.git")
        XCTAssertEqual(alpha.name, "alpha")
        XCTAssertFalse(alpha.isInsideAppContainer)
        XCTAssertEqual(alpha.url.lastPathComponent, "alpha")

        let beta = try XCTUnwrap(results.first { $0.relativePath == "nested/deep/beta" })
        XCTAssertNil(beta.remoteURL)

        let fileGit = try XCTUnwrap(results.first { $0.relativePath == "filegit" })
        XCTAssertEqual(fileGit.name, "filegit")
    }

    func testGitRepoScannerMarksContainerResultsAndRespectsDepthLimit() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("SyncMD-ScanDepth-\(UUID().uuidString)", isDirectory: true)
        // D1/D2/D3/D4/D5/at-limit/.git sits exactly at depth 6.
        try fm.createDirectory(
            at: root.appendingPathComponent("D1/D2/D3/D4/D5/at-limit/.git"),
            withIntermediateDirectories: true
        )
        // D1/D2/D3/D4/D5/D6/too-deep/.git sits one level past the boundary.
        try fm.createDirectory(
            at: root.appendingPathComponent("D1/D2/D3/D4/D5/D6/too-deep/.git"),
            withIntermediateDirectories: true
        )
        defer { try? fm.removeItem(at: root) }

        let results = GitRepoScanner.discoverRepositories(
            root: root,
            maxDepth: GitRepoScanner.defaultMaxDepth,
            isInsideAppContainer: true
        )

        XCTAssertEqual(results.map(\.relativePath), ["D1/D2/D3/D4/D5/at-limit"])
        XCTAssertTrue(results.allSatisfy(\.isInsideAppContainer))
    }

    func testGitRepoScannerReturnsGrantRootWhenRootItselfIsARepository() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("SyncMD-ScanRoot-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("sub-repo/.git"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let results = GitRepoScanner.discoverRepositories(root: root)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.relativePath, "")
        XCTAssertEqual(results.first?.url.standardizedFileURL.path, root.standardizedFileURL.path)
        XCTAssertEqual(results.first?.name, root.lastPathComponent)
    }

    func testGitRepoScannerPreservesRelativePathThroughSymlinkedRootAncestor() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("SyncMD-ScanSymlink-\(UUID().uuidString)", isDirectory: true)
        let realRoot = root.appendingPathComponent("real/grant", isDirectory: true)
        try fm.createDirectory(
            at: realRoot.appendingPathComponent("projects/notes/.git", isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? fm.removeItem(at: root) }

        // Mirrors iOS's /var -> /private/var alias: the selected root retains
        // the symlink, while FileManager returns resolved descendant URLs.
        let alias = root.appendingPathComponent("varlike", isDirectory: true)
        try fm.createSymbolicLink(
            at: alias,
            withDestinationURL: root.appendingPathComponent("real", isDirectory: true)
        )
        let selectedRoot = alias.appendingPathComponent("grant", isDirectory: true)

        let results = GitRepoScanner.discoverRepositories(root: selectedRoot)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.relativePath, "projects/notes")
        XCTAssertEqual(results.first?.name, "notes")
    }

    func testDiscoveryDeduplicatesCanonicalPathsAcrossScanSources() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("SyncMD-ScanDedup-\(UUID().uuidString)", isDirectory: true)
        let realRoot = root.appendingPathComponent("real", isDirectory: true)
        let realRepo = realRoot.appendingPathComponent("shared", isDirectory: true)
        let otherRepo = realRoot.appendingPathComponent("other", isDirectory: true)
        try fm.createDirectory(at: realRepo, withIntermediateDirectories: true)
        try fm.createDirectory(at: otherRepo, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let aliasRoot = root.appendingPathComponent("alias", isDirectory: true)
        try fm.createSymbolicLink(at: aliasRoot, withDestinationURL: realRoot)
        let aliasedRepo = aliasRoot.appendingPathComponent("shared", isDirectory: true)

        let containerResult = DiscoveredRepo(
            url: realRepo,
            relativePath: "shared",
            remoteURL: "https://github.com/owner/shared.git",
            isInsideAppContainer: true
        )
        let duplicateGrantResult = DiscoveredRepo(
            url: aliasedRepo,
            relativePath: "shared",
            remoteURL: "https://github.com/owner/shared.git",
            isInsideAppContainer: false
        )
        let uniqueGrantResult = DiscoveredRepo(
            url: otherRepo,
            relativePath: "other",
            remoteURL: nil,
            isInsideAppContainer: false
        )

        XCTAssertEqual(containerResult.id, duplicateGrantResult.id)
        let visible = GitRepoScanner.deduplicatedRepositories(
            [duplicateGrantResult, uniqueGrantResult, uniqueGrantResult],
            excluding: [containerResult]
        )
        XCTAssertEqual(visible.map(\.id), [uniqueGrantResult.id])
    }

    @MainActor
    func testRepoDiscoverySubtitleDoesNotExposeOptionalOwner() {
        let repo = DiscoveredRepo(
            url: URL(fileURLWithPath: "/tmp/notes"),
            relativePath: "notes",
            remoteURL: "https://github.com/owner/notes.git",
            isInsideAppContainer: false
        )

        let subtitle = RepoDiscoveryView.repositorySubtitle(for: repo)
        XCTAssertEqual(subtitle, "owner/notes")
        XCTAssertFalse(subtitle.contains("Optional"))
    }

    @MainActor
    private func bookmarkRecoveryFixture() throws -> (root: URL, grant: URL, file: URL, repo: RepoConfig, git: FakeGitRepository) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bookmark-recovery-\(UUID())", isDirectory: true)
        let grant = root.appendingPathComponent("grant", isDirectory: true)
        let workingCopy = grant.appendingPathComponent("projects/notes", isDirectory: true)
        try FileManager.default.createDirectory(at: workingCopy.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "[remote \"origin\"]\n\turl = https://github.com/owner/notes.git\n".write(
            to: workingCopy.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        try Data("local edits must survive".utf8).write(to: workingCopy.appendingPathComponent("Note.md"))
        let repo = RepoConfig(
            repoURL: "https://github.com/owner/notes.git", branch: "main", authorName: "Test", authorEmail: "test@example.com",
            vaultFolderName: "notes", customVaultBookmarkData: Data("invalid bookmark".utf8),
            customVaultRelativePath: "projects/notes", authMethod: GitAuthMethod.none,
            gitState: GitState(commitSHA: "aaaa", treeSHA: "tree", branch: "main", blobSHAs: ["Note.md": "blob"], lastSyncDate: .distantPast))
        let file = root.appendingPathComponent("repos.json")
        try RepoPersistenceStore().replaceAll([repo], at: file)
        return (root, grant, file, repo, FakeGitRepository(repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: "aaaa", changeCount: 0)))
    }

    @MainActor
    func testInvalidExternalBookmarkRelaunchDoesNotFallbackOrClearClone() async throws {
        let f = try bookmarkRecoveryFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var factoryCalls = 0
        let state = AppState(gitRepositoryFactory: { _ in factoryCalls += 1; return f.git }, reposFileURL: f.file)
        XCTAssertEqual(state.vaultAccessErrors[f.repo.id], .unresolvedBookmark)
        XCTAssertNil(state.vaultURL(for: f.repo.id))
        XCTAssertTrue(state.isUsingCustomLocation(for: f.repo.id))
        state.validateClonedRepos()
        state.detectChanges(repoID: f.repo.id)
        guard case .unavailable = await state.pullOnly(repoID: f.repo.id, showsProgressDelay: false) else {
            return XCTFail("Pull must report unavailable access, not a deleted clone")
        }
        XCTAssertThrowsError(try state.serializedRepository(repoID: f.repo.id))
        XCTAssertEqual(factoryCalls, 0)
        XCTAssertEqual(state.repo(id: f.repo.id)?.gitState, f.repo.gitState)
        XCTAssertEqual(try RepoPersistenceStore().loadStrict(from: f.file).first, f.repo)
    }

    @MainActor
    func testUnavailableExternalVaultReservesItsCloneNameWithoutFallback() throws {
        let f = try bookmarkRecoveryFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let state = AppState(gitRepositoryFactory: { _ in
            XCTFail("An unresolved grant must not construct a Git service")
            return f.git
        }, reposFileURL: f.file)
        let candidate = RepoConfig(repoURL: "file:///missing.git", branch: "main", authorName: "Tests",
                                   authorEmail: "tests@example.com", vaultFolderName: "notes")
        state.repos.append(candidate)
        let parent = f.root.appendingPathComponent("new-destination", isDirectory: true)
        XCTAssertTrue(state.isVaultFolderInUse("notes", in: parent))
        XCTAssertNotNil(state.cloneTargetConflict(parent.appendingPathComponent("notes", isDirectory: true),
                                                  repoID: candidate.id, anchor: parent))
        XCTAssertEqual(state.repo(id: f.repo.id), f.repo)
        XCTAssertTrue(f.git.cloneRemoteURLs.isEmpty)
    }

    @MainActor
    func testDeniedExternalBookmarkDoesNotCacheURLOrRenewStaleData() async throws {
        let f = try bookmarkRecoveryFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var renewals = 0
        let access = AppState.VaultBookmarkAccess(resolve: { _ in (f.grant, true) }, start: { _ in false }, stop: { _ in XCTFail("Denied scope must not be stopped") }, create: { _ in renewals += 1; return Data() })
        let state = AppState(gitRepositoryFactory: { _ in XCTFail("Denied access must not construct Git service"); return f.git }, reposFileURL: f.file, vaultBookmarkAccess: access)
        XCTAssertEqual(state.vaultAccessErrors[f.repo.id], .deniedScope)
        XCTAssertNil(state.vaultURL(for: f.repo.id))
        guard case .unavailable = await state.pullOnly(repoID: f.repo.id, showsProgressDelay: false) else { return XCTFail("Expected unavailable") }
        XCTAssertEqual(renewals, 0)
        XCTAssertEqual(try RepoPersistenceStore().loadStrict(from: f.file).first, f.repo)
    }

    @MainActor
    func testStaleExternalBookmarkRenewsOnlyAfterScopeAcquisition() throws {
        let f = try bookmarkRecoveryFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var started = false
        let refreshed = Data("refreshed".utf8)
        let access = AppState.VaultBookmarkAccess(resolve: { _ in (f.grant, true) }, start: { _ in started = true; return true }, stop: { _ in }, create: { _ in XCTAssertTrue(started); return refreshed })
        let state = AppState(gitRepositoryFactory: { _ in f.git }, reposFileURL: f.file, vaultBookmarkAccess: access)
        XCTAssertEqual(state.vaultURL(for: f.repo.id), f.grant.appendingPathComponent("projects/notes", isDirectory: true))
        XCTAssertNil(state.vaultAccessErrors[f.repo.id])
        XCTAssertEqual(try RepoPersistenceStore().loadStrict(from: f.file).first?.customVaultBookmarkData, refreshed)
        XCTAssertEqual(state.repo(id: f.repo.id)?.gitState, f.repo.gitState)
    }

    @MainActor
    func testStaleBookmarkRenewalFailurePreservesOriginalAndAllowsPull() async throws {
        let f = try bookmarkRecoveryFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let access = AppState.VaultBookmarkAccess(resolve: { _ in (f.grant, true) }, start: { _ in true }, stop: { _ in }, create: { _ in throw AppState.VaultAccessError.deniedScope })
        let state = AppState(gitRepositoryFactory: { _ in f.git }, reposFileURL: f.file, vaultBookmarkAccess: access)
        guard case .upToDate = await state.pullOnly(repoID: f.repo.id, showsProgressDelay: false) else { return XCTFail("Resolved stale bookmark still grants access") }
        XCTAssertEqual(f.git.executePullOnlyCallCount, 1)
        XCTAssertEqual(state.repo(id: f.repo.id)?.customVaultBookmarkData, f.repo.customVaultBookmarkData)
    }

    @MainActor
    func testExternalMissingGitMarkerPreservesClonedMetadata() throws {
        let f = try bookmarkRecoveryFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.git.hasGitDirectoryValue = false
        let access = AppState.VaultBookmarkAccess(resolve: { _ in (f.grant, false) }, start: { _ in true }, stop: { _ in })
        let state = AppState(gitRepositoryFactory: { _ in f.git }, reposFileURL: f.file, vaultBookmarkAccess: access)
        XCTAssertEqual(state.vaultAccessErrors[f.repo.id], .unavailableFolder)
        XCTAssertNil(state.vaultURL(for: f.repo.id))
        state.detectChanges(repoID: f.repo.id)
        XCTAssertEqual(try RepoPersistenceStore().loadStrict(from: f.file).first, f.repo)
    }

    @MainActor
    func testNativeParentGrantFollowsRenamedWorkingCopyChildWithoutResettingMetadata() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("native-bookmark-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let original = root.appendingPathComponent("notes", isDirectory: true)
        try fm.moveItem(at: makeTemporaryGitRepository(prefix: "NativeBookmark"), to: original)
        let note = original.appendingPathComponent("Note.md")
        try "base\n".write(to: note, atomically: true, encoding: .utf8)
        let native = LocalGitService(localURL: original)
        try await native.stage(path: "Note.md")
        let sha = try await native.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let info = try await native.repoInfo()
        let unpublished = Data("unpublished local note\n".utf8)
        try unpublished.write(to: note)
        let config = RepoConfig(repoURL: "", branch: "main", authorName: "Tests", authorEmail: "tests@example.com",
                                vaultFolderName: "notes", customVaultBookmarkData: Data("granted parent".utf8),
                                customLocationIsParent: true, authMethod: GitAuthMethod.none,
                                gitState: GitState(commitSHA: sha, treeSHA: "", branch: info.branch,
                                                   blobSHAs: [:], lastSyncDate: .distantPast))
        let inventory = root.appendingPathComponent("repos.json")
        try RepoPersistenceStore().replaceAll([config], at: inventory)
        let renamed = root.appendingPathComponent("notes-renamed", isDirectory: true)
        try fm.moveItem(at: original, to: renamed)
        // Only the OS grant boundary is injected. Missing-path detection and
        // independent verification use actual native Git repositories/files.
        let access = AppState.VaultBookmarkAccess(resolve: { _ in (root, false) }, start: { _ in true }, stop: { _ in })
        let state = AppState(gitRepositoryFactory: { url in
            // Issue #50: the renamed child (same HEAD, no other candidate) is
            // followed. Never a fallback outside the grant or a fresh clone.
            XCTAssertEqual(url, renamed, "Only the renamed working copy may be opened")
            return LocalGitService(localURL: url)
        }, reposFileURL: inventory, vaultBookmarkAccess: access)
        XCTAssertNil(state.vaultAccessErrors[config.id])
        XCTAssertEqual(state.vaultURL(for: config.id), renamed)
        XCTAssertTrue(state.repo(id: config.id)?.isCloned == true)
        state.detectChanges(repoID: config.id)
        XCTAssertTrue(state.repo(id: config.id)?.isCloned == true, "Refresh must retain the saved clone")
        var expected = config
        expected.vaultFolderName = "notes-renamed"
        XCTAssertEqual(try RepoPersistenceStore().loadStrict(from: inventory).first, expected,
                       "Only the folder name changes; persisted Git state is kept")
        let retained = try await LocalGitService(localURL: renamed).repoInfo()
        XCTAssertEqual(retained.commitSHA, sha)
        XCTAssertEqual(retained.changeCount, 1)
        XCTAssertEqual(try Data(contentsOf: renamed.appendingPathComponent("Note.md")), unpublished)
    }

    @MainActor
    func testReauthorizationThenRelaunchPullPreservesFilesAndGrantRelativePath() async throws {
        let f = try bookmarkRecoveryFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let workingCopy = f.grant.appendingPathComponent("projects/notes", isDirectory: true)
        let note = workingCopy.appendingPathComponent("Note.md")
        let bytes = try Data(contentsOf: note)
        let renewed = Data("renewed".utf8)
        var stops = 0
        let access = AppState.VaultBookmarkAccess(resolve: { data in
            guard data == renewed else { throw AppState.VaultAccessError.unresolvedBookmark }
            return (f.grant, false)
        }, start: { _ in true }, stop: { _ in stops += 1 }, create: { _ in renewed })
        let state = AppState(gitRepositoryFactory: { url in XCTAssertEqual(url, workingCopy); return f.git }, reposFileURL: f.file, vaultBookmarkAccess: access)
        // Picking the working copy instead of the original grant root is rejected.
        XCTAssertThrowsError(try state.reauthorizeVaultLocation(workingCopy, for: f.repo.id))
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(try RepoPersistenceStore().loadStrict(from: f.file).first, f.repo)
        try state.reauthorizeVaultLocation(f.grant, for: f.repo.id)
        XCTAssertNil(state.vaultAccessErrors[f.repo.id])
        XCTAssertEqual(state.repo(id: f.repo.id)?.gitState, f.repo.gitState)
        XCTAssertEqual(state.repo(id: f.repo.id)?.customVaultRelativePath, "projects/notes")
        let relaunched = AppState(gitRepositoryFactory: { url in XCTAssertEqual(url, workingCopy); return f.git }, reposFileURL: f.file, vaultBookmarkAccess: access)
        guard case .upToDate = await relaunched.pullOnly(repoID: f.repo.id, showsProgressDelay: false) else { return XCTFail("Expected successful pull after relaunch") }
        XCTAssertEqual(f.git.executePullOnlyCallCount, 1)
        XCTAssertTrue(f.git.cloneRemoteURLs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: note), bytes)
        XCTAssertEqual(relaunched.repo(id: f.repo.id)?.gitState, f.repo.gitState)
    }

    @MainActor
    func testReauthorizationSupportsDirectParentAndEmptyRelativePathBookmarks() throws {
        for mode in 0..<3 {
            let f = try bookmarkRecoveryFixture()
            defer { try? FileManager.default.removeItem(at: f.root) }
            let workingCopy = f.grant.appendingPathComponent("projects/notes", isDirectory: true)
            var config = f.repo
            config.customVaultRelativePath = mode == 2 ? "" : nil
            config.customLocationIsParent = mode == 1
            try RepoPersistenceStore().replaceAll([config], at: f.file)
            let selected = mode == 1 ? workingCopy.deletingLastPathComponent() : workingCopy
            let access = AppState.VaultBookmarkAccess(resolve: { _ in throw AppState.VaultAccessError.unresolvedBookmark }, start: { _ in true }, stop: { _ in }, create: { _ in Data("new".utf8) })
            let state = AppState(gitRepositoryFactory: { url in XCTAssertEqual(url, workingCopy); return f.git }, reposFileURL: f.file, vaultBookmarkAccess: access)
            // A .git file is also a valid marker; no remote lookup or rewrite is needed.
            if mode == 2 {
                try FileManager.default.removeItem(at: workingCopy.appendingPathComponent(".git"))
                try Data("gitdir: ../metadata".utf8).write(to: workingCopy.appendingPathComponent(".git"))
            }
            try state.reauthorizeVaultLocation(selected, for: config.id)
            XCTAssertEqual(state.vaultURL(for: config.id), workingCopy)
            XCTAssertEqual(state.repo(id: config.id)?.customLocationIsParent, config.customLocationIsParent)
            XCTAssertEqual(state.repo(id: config.id)?.customVaultRelativePath, config.customVaultRelativePath)
            XCTAssertEqual(state.repo(id: config.id)?.gitState, config.gitState)
        }
    }

    @MainActor
    func testFailedReauthorizationPreservesOldScopeBookmarkAndFiles() throws {
        let f = try bookmarkRecoveryFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var grantAllowed = true
        var stops = 0
        let access = AppState.VaultBookmarkAccess(resolve: { _ in (f.grant, false) }, start: { _ in grantAllowed }, stop: { _ in stops += 1 }, create: { _ in throw AppState.VaultAccessError.deniedScope })
        let state = AppState(gitRepositoryFactory: { _ in f.git }, reposFileURL: f.file, vaultBookmarkAccess: access)
        let originalURL = state.vaultURL(for: f.repo.id)
        grantAllowed = false
        XCTAssertThrowsError(try state.reauthorizeVaultLocation(f.grant, for: f.repo.id))
        XCTAssertEqual(stops, 0, "Never stop a scope that was denied")
        grantAllowed = true
        XCTAssertThrowsError(try state.reauthorizeVaultLocation(f.grant, for: f.repo.id))
        XCTAssertEqual(stops, 1, "Only the newly acquired scope should be released")
        XCTAssertEqual(state.vaultURL(for: f.repo.id), originalURL)
        XCTAssertEqual(try RepoPersistenceStore().loadStrict(from: f.file).first, f.repo)
        XCTAssertEqual(try Data(contentsOf: f.grant.appendingPathComponent("projects/notes/Note.md")), Data("local edits must survive".utf8))
    }

    func testRepoConfigLegacyDecodeDefaultsRelativePathNil() throws {
        let repo = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(repo)) as? [String: Any])
        json.removeValue(forKey: "customVaultRelativePath")
        let decoded = try JSONDecoder().decode(RepoConfig.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.customVaultRelativePath)

        var anchored = repo
        anchored.customVaultRelativePath = "projects/notes"
        XCTAssertNotNil(anchored.customVaultRelativePath)
        let roundTripped = try JSONDecoder().decode(RepoConfig.self, from: JSONEncoder().encode(anchored))
        XCTAssertEqual(roundTripped.customVaultRelativePath, "projects/notes")
    }

    func testRepoPersistenceStoreMergesCustomVaultRelativePath() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("relative-path-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RepoPersistenceStore()
        let original = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")
        try store.replaceAll([original], at: fileURL)

        var anchored = original
        anchored.customVaultRelativePath = "repos/notes"
        anchored.customVaultBookmarkData = Data("bookmark".utf8)
        _ = try store.apply([.update(original: original, modified: anchored)], to: fileURL)

        var unrelated = anchored
        unrelated.branch = "notes"
        _ = try store.apply([.update(original: anchored, modified: unrelated)], to: fileURL)

        let persisted = try XCTUnwrap(store.loadStrict(from: fileURL).first)
        XCTAssertEqual(persisted.customVaultRelativePath, "repos/notes")
        XCTAssertNotNil(persisted.customVaultBookmarkData)
        XCTAssertEqual(persisted.branch, "notes")
        XCTAssertTrue(persisted.isExternalLocalRepository)
    }

    @MainActor
    func testAppStateAddLocalRepoAnchorsRelativePathToGrantRoot() async throws {
        let fm = FileManager.default
        let grantRoot = fm.temporaryDirectory
            .appendingPathComponent("SyncMD-Grant-\(UUID().uuidString)", isDirectory: true)
        let repoURL = grantRoot.appendingPathComponent("projects/notes", isDirectory: true)
        let gitDir = repoURL.appendingPathComponent(".git", isDirectory: true)
        try fm.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try "\n[remote \"origin\"]\n\turl = https://github.com/owner/notes.git\n".write(
            to: gitDir.appendingPathComponent("config"), atomically: true, encoding: .utf8
        )
        defer { try? fm.removeItem(at: grantRoot) }

        let bookmark = try grantRoot.bookmarkData()
        let reposFile = fm.temporaryDirectory.appendingPathComponent("repos-discovery-\(UUID()).json")
        defer { try? fm.removeItem(at: reposFile) }

        let fixtureRepository = FakeGitRepository(
            repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: "aaaa", changeCount: 0)
        )
        let appState = AppState(
            gitRepositoryFactory: { url in
                XCTAssertEqual(url.standardizedFileURL.path, repoURL.standardizedFileURL.path)
                return fixtureRepository
            },
            reposFileURL: reposFile,
            loadPersistedState: false
        )

        await appState.addLocalRepo(
            url: repoURL,
            bookmarkData: bookmark,
            authorName: "Discoverer",
            authorEmail: "discover@example.com",
            relativePath: "projects/notes"
        )
        await appState.addLocalRepo(
            url: repoURL,
            bookmarkData: bookmark,
            authorName: "Discoverer",
            authorEmail: "discover@example.com",
            relativePath: "projects/notes"
        )

        XCTAssertEqual(appState.repos.count, 1)
        let added = try XCTUnwrap(appState.repos.first)
        XCTAssertEqual(added.customVaultRelativePath, "projects/notes")
        XCTAssertEqual(added.repoURL, "https://github.com/owner/notes.git")
        XCTAssertEqual(added.vaultFolderName, "notes")
        XCTAssertTrue(added.isExternalLocalRepository)
        XCTAssertFalse(added.isGitSyncManagedStorage)
        XCTAssertEqual(
            appState.vaultURL(for: added.id)?.standardizedFileURL.path,
            repoURL.standardizedFileURL.path
        )
        XCTAssertTrue(appState.isRepoAlreadyTracked(atPath: repoURL.path))
        XCTAssertFalse(appState.isRepoAlreadyTracked(atPath: grantRoot.path))
    }

    @MainActor
    func testAppStateRelinkManagedRepoUsesDocumentsRelativePath() async throws {
        let fm = FileManager.default
        let documents = AppState.appDocumentsDirectory
        let repoName = "ScanRelink-\(UUID().uuidString.prefix(8))"
        let repoURL = documents.appendingPathComponent(repoName, isDirectory: true)
        let gitDir = repoURL.appendingPathComponent(".git", isDirectory: true)
        try fm.createDirectory(at: gitDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        let reposFile = fm.temporaryDirectory.appendingPathComponent("repos-relink-\(UUID()).json")
        defer { try? fm.removeItem(at: reposFile) }

        let fixtureRepository = FakeGitRepository(
            repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: "bbbb", changeCount: 0)
        )
        let appState = AppState(
            gitRepositoryFactory: { _ in fixtureRepository },
            reposFileURL: reposFile,
            loadPersistedState: false
        )

        await appState.relinkManagedRepo(
            atURL: repoURL,
            authorName: "Relinker",
            authorEmail: "relink@example.com"
        )
        await appState.relinkManagedRepo(
            atURL: repoURL,
            authorName: "Relinker",
            authorEmail: "relink@example.com"
        )

        XCTAssertEqual(appState.repos.count, 1)
        let added = try XCTUnwrap(appState.repos.first)
        XCTAssertEqual(added.customVaultRelativePath, repoName)
        XCTAssertNil(added.customVaultBookmarkData)
        XCTAssertTrue(added.isGitSyncManagedStorage)
        XCTAssertFalse(added.isExternalLocalRepository)
        XCTAssertEqual(
            appState.vaultURL(for: added.id)?.standardizedFileURL.path,
            repoURL.standardizedFileURL.path
        )
    }

    @MainActor
    func testAppStateRelinkManagedRepoAcceptsSymlinkedDocumentsPath() async throws {
        let fm = FileManager.default
        let documents = AppState.appDocumentsDirectory
        let repoName = "ScanRelinkAlias-\(UUID().uuidString.prefix(8))"
        let repoURL = documents.appendingPathComponent(repoName, isDirectory: true)
        try fm.createDirectory(
            at: repoURL.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )

        let aliasRoot = fm.temporaryDirectory
            .appendingPathComponent("SyncMD-DocumentsAlias-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: aliasRoot, withIntermediateDirectories: true)
        let documentsAlias = aliasRoot.appendingPathComponent("Documents", isDirectory: true)
        try fm.createSymbolicLink(at: documentsAlias, withDestinationURL: documents)
        let aliasedRepoURL = documentsAlias.appendingPathComponent(repoName, isDirectory: true)

        let reposFile = fm.temporaryDirectory.appendingPathComponent("repos-relink-alias-\(UUID()).json")
        defer {
            try? fm.removeItem(at: repoURL)
            try? fm.removeItem(at: aliasRoot)
            try? fm.removeItem(at: reposFile)
        }

        let fixtureRepository = FakeGitRepository(
            repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: "cccc", changeCount: 0)
        )
        let appState = AppState(
            gitRepositoryFactory: { _ in fixtureRepository },
            reposFileURL: reposFile,
            loadPersistedState: false
        )

        await appState.relinkManagedRepo(
            atURL: aliasedRepoURL,
            authorName: "Relinker",
            authorEmail: "relink@example.com"
        )

        let added = try XCTUnwrap(appState.repos.first)
        XCTAssertEqual(added.customVaultRelativePath, repoName)
        XCTAssertEqual(
            AppState.canonicalFilePath(for: try XCTUnwrap(appState.vaultURL(for: added.id))),
            AppState.canonicalFilePath(for: repoURL)
        )
        XCTAssertTrue(appState.isRepoAlreadyTracked(atPath: aliasedRepoURL.path))
    }

    func testRepoPersistenceStoreMergesAssistPolicyAndHealthFields() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("assist-merge-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RepoPersistenceStore()
        let original = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")
        try store.replaceAll([original], at: fileURL)
        var policy = original
        policy.assist.enabled = true
        policy.assist.networkPolicy = .wifiOnly
        policy.assist.excludedFromAutomaticSync = true
        policy.assist.githubRepositoryID = 42
        policy.assist.githubRepositoryFullName = "owner/repo"
        policy.assist.linkedGitHubInstallationID = 101
        policy.assist.enrolledBranch = "main"
        policy.assist.enrollmentStatus = .enrolled
        policy.assist.enrollmentMessage = "ready"
        policy.assist.enrollmentLastAttemptDate = Date(timeIntervalSince1970: 123)
        var health = original
        health.assist.health = RepoAssistHealth(kind: .attention, attention: .localChanges, message: "dirty")
        _ = try store.apply([.update(original: original, modified: policy)], to: fileURL)
        _ = try store.apply([.update(original: original, modified: health)], to: fileURL)
        let result = try XCTUnwrap(store.loadStrict(from: fileURL).first)
        XCTAssertFalse(result.assist.enabled)
        XCTAssertEqual(result.assist.networkPolicy, .wifiOnly)
        XCTAssertTrue(result.assist.excludedFromAutomaticSync)
        XCTAssertNil(result.assist.channel)
        XCTAssertNil(result.assist.githubRepositoryID)
        XCTAssertNil(result.assist.githubRepositoryFullName)
        XCTAssertNil(result.assist.linkedGitHubInstallationID)
        XCTAssertNil(result.assist.enrolledBranch)
        XCTAssertEqual(result.assist.enrollmentStatus, .excluded)
        XCTAssertEqual(result.assist.enrollmentMessage, "ready")
        XCTAssertEqual(result.assist.enrollmentLastAttemptDate, Date(timeIntervalSince1970: 123))
        XCTAssertEqual(result.assist.health.attention, .localChanges)
    }

    func testRepoPersistenceExclusionDominatesStaleEnrollmentWhenExclusionWritesLast() throws {
        try assertAssistExclusionDominates(enrollmentWritesLast: false)
    }

    func testRepoPersistenceExclusionDominatesStaleEnrollmentWhenEnrollmentWritesLast() throws {
        try assertAssistExclusionDominates(enrollmentWritesLast: true)
    }

    private func assertAssistExclusionDominates(enrollmentWritesLast: Bool) throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("assist-exclusion-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RepoPersistenceStore()
        var original = RepoConfig(repoURL: "one/repo", branch: "main", authorName: "One",
                                  authorEmail: "one@example.com", vaultFolderName: "one")
        original.assist = RepoAssistSettings(
            enabled: true, channel: "original_channel_123", githubRepositoryID: 1,
            githubRepositoryFullName: "one/repo", linkedGitHubInstallationID: 10,
            enrolledBranch: "main", enrollmentStatus: .enrolled
        )
        try store.replaceAll([original], at: fileURL)
        var exclusion = original
        exclusion.assist.excludedFromAutomaticSync = true
        exclusion.assist.enabled = false
        exclusion.assist.channel = nil
        exclusion.assist.githubRepositoryID = nil
        exclusion.assist.githubRepositoryFullName = nil
        exclusion.assist.linkedGitHubInstallationID = nil
        exclusion.assist.enrolledBranch = nil
        exclusion.assist.enrollmentStatus = .excluded
        var staleEnrollment = original
        staleEnrollment.assist.channel = "stale_channel_456"
        staleEnrollment.assist.githubRepositoryID = 2
        staleEnrollment.assist.linkedGitHubInstallationID = 20

        let first = enrollmentWritesLast ? exclusion : staleEnrollment
        let second = enrollmentWritesLast ? staleEnrollment : exclusion
        _ = try store.apply([.update(original: original, modified: first)], to: fileURL)
        _ = try store.apply([.update(original: original, modified: second)], to: fileURL)

        let assist = try XCTUnwrap(store.loadStrict(from: fileURL).first).assist
        XCTAssertTrue(assist.excludedFromAutomaticSync)
        XCTAssertFalse(assist.enabled)
        XCTAssertNil(assist.channel)
        XCTAssertNil(assist.githubRepositoryID)
        XCTAssertNil(assist.githubRepositoryFullName)
        XCTAssertNil(assist.linkedGitHubInstallationID)
        XCTAssertNil(assist.enrolledBranch)
        XCTAssertEqual(assist.enrollmentStatus, .excluded)
    }

    func testHistoricalAssistObjectDecodeUsesSafeDefaults() throws {
        let data = Data("""
        {
          "enabled": true,
          "channel": "legacy_channel_123",
          "selectedBranch": "main",
          "networkPolicy": "any",
          "powerPolicy": "any",
          "health": { "kind": "never" }
        }
        """.utf8)
        let assist = try JSONDecoder().decode(RepoAssistSettings.self, from: data)
        XCTAssertTrue(assist.enabled)
        XCTAssertEqual(assist.channel, "legacy_channel_123")
        XCTAssertEqual(assist.enrollmentStatus, .enrolled)
        XCTAssertFalse(assist.excludedFromAutomaticSync)
        XCTAssertNil(assist.githubRepositoryID)
        XCTAssertNil(assist.linkedGitHubInstallationID)
    }

    @MainActor
    func testGitHubCanonicalIdentityRequiresExactOwnerAndRepository() {
        XCTAssertEqual(GitRemoteURL.parse("https://github.com/Owner/Repo.git")?.canonicalGitHubFullName, "Owner/Repo")
        XCTAssertEqual(GitRemoteURL.parse("Owner/Repo")?.canonicalGitHubFullName, "Owner/Repo")
        XCTAssertEqual(GitRemoteURL.parse("git@github.com:Owner/Repo.git")?.canonicalGitHubFullName, "Owner/Repo")
        XCTAssertNil(GitRemoteURL.parse("https://github.example/Owner/Repo")?.canonicalGitHubFullName)
        XCTAssertNil(GitRemoteURL.parse("https://github.com/Owner/Repo/issues")?.canonicalGitHubFullName)
    }

    func testGitHubExactRepositoryLookupClassifiesRateLimited403SeparatelyFromPermission403() {
        let exhausted = GitHubService.repositoryLookupError(
            statusCode: 403,
            headers: ["X-RateLimit-Remaining": "0"],
            body: Data("{\"message\":\"Forbidden\"}".utf8)
        )
        let retryAfter = GitHubService.repositoryLookupError(
            statusCode: 403,
            headers: ["Retry-After": "60"],
            body: Data()
        )
        let secondary = GitHubService.repositoryLookupError(
            statusCode: 403,
            headers: [:],
            body: Data("{\"message\":\"You have exceeded a secondary rate limit\"}".utf8)
        )
        let permission = GitHubService.repositoryLookupError(
            statusCode: 403,
            headers: ["X-RateLimit-Remaining": "4999"],
            body: Data("{\"message\":\"Resource not accessible by personal access token\"}".utf8)
        )

        if case .rateLimited = exhausted {} else { XCTFail("Exhausted primary limit must be transient") }
        if case .rateLimited = retryAfter {} else { XCTFail("Retry-After must be transient") }
        if case .rateLimited = secondary {} else { XCTFail("Secondary rate limit must be transient") }
        if case .forbidden = permission {} else { XCTFail("A genuine permission 403 must remain definitive") }
    }

    @MainActor
    func testPremiumRuntimeGlobalPreferenceDefaultsOffWithoutAutomaticWork() async {
        let harness = await PremiumRuntimeTestHarness.make(
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }

        XCTAssertFalse(harness.runtime.automaticallySyncAllRepositories)
        XCTAssertFalse(harness.runtime.automaticallyPullRemoteChanges)
        XCTAssertFalse(harness.runtime.automaticallyPushLocalChanges, "Automatic publishing must default off")
        XCTAssertFalse(harness.provider.repo.assist.enabled == false && harness.provider.repo.assist.enrollmentStatus == .enrolled,
                       "No repository is included before the global preference is enabled")

        harness.runtime.setAutomaticallyPushLocalChanges(true)
        XCTAssertTrue(harness.runtime.automaticallyPushLocalChanges)
        let restored = await PremiumRuntimeTestHarness.make(
            defaultsSuite: harness.defaultsSuite,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        XCTAssertTrue(restored.runtime.automaticallyPushLocalChanges, "Publishing consent persists across relaunch")
        harness.runtime.setAutomaticallyPushLocalChanges(false)
        XCTAssertFalse(harness.runtime.automaticallyPushLocalChanges)
        restored.cleanup()
    }

    @MainActor
    func testPremiumRuntimeColdLaunchRestoredPullRegistersOnceAndSchedulesImmediately() async {
        let defaultsSuite = "premium-runtime-cold-pull-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(true, forKey: "premium.automatic-sync.v1")
        defaults.set(true, forKey: "premium.automatic-pull.v1")
        defaults.set(false, forKey: "premium.automatic-push.v1")
        let scheduler = RecordingBackgroundProcessingScheduler()

        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            backgroundScheduler: scheduler
        )
        defer { harness.cleanup() }

        XCTAssertEqual(scheduler.registerCount, 1)
        XCTAssertEqual(scheduler.scheduleCount, 1)
        XCTAssertEqual(scheduler.cancelCount, 0)
        XCTAssertTrue(harness.runtime.automaticallyPullRemoteChanges)
        XCTAssertFalse(harness.runtime.automaticallyPushLocalChanges)
    }

    @MainActor
    func testPremiumRuntimeColdLaunchRestoredPushRegistersOnceAndSchedulesImmediately() async {
        let defaultsSuite = "premium-runtime-cold-push-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(true, forKey: "premium.automatic-sync.v1")
        defaults.set(false, forKey: "premium.automatic-pull.v1")
        defaults.set(true, forKey: "premium.automatic-push.v1")
        let scheduler = RecordingBackgroundProcessingScheduler()

        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            backgroundScheduler: scheduler
        )
        defer { harness.cleanup() }

        XCTAssertEqual(scheduler.registerCount, 1)
        XCTAssertEqual(scheduler.scheduleCount, 1)
        XCTAssertEqual(scheduler.cancelCount, 0)
        XCTAssertFalse(harness.runtime.automaticallyPullRemoteChanges)
        XCTAssertTrue(harness.runtime.automaticallyPushLocalChanges)
    }

    @MainActor
    func testPremiumRuntimeColdProcessingIncludesClonedRepositoriesOnConfiguredBranches() async {
        let defaultsSuite = "premium-runtime-cold-inventory-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(true, forKey: "premium.automatic-sync.v1")
        defaults.set(true, forKey: "premium.automatic-pull.v1")
        defaults.set(false, forKey: "premium.automatic-push.v1")
        var cloned = RepoConfig(
            repoURL: "owner/new", branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: "new"
        )
        cloned.gitState.commitSHA = String(repeating: "1", count: 40)
        cloned.assist = RepoAssistSettings(networkPolicy: .wifiOnly, powerPolicy: .externalPowerOnly)
        var stale = RepoConfig(
            repoURL: "owner/stale", branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: "stale"
        )
        stale.gitState.commitSHA = cloned.gitState.commitSHA
        stale.assist = RepoAssistSettings(enabled: true, selectedBranch: "old-branch", enrollmentStatus: .enrolled)
        var excluded = RepoConfig(
            repoURL: "owner/excluded", branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: "excluded"
        )
        excluded.gitState.commitSHA = cloned.gitState.commitSHA
        excluded.assist = RepoAssistSettings(excludedFromAutomaticSync: true)
        let uncloned = RepoConfig(
            repoURL: "owner/uncloned", branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: "uncloned"
        )
        let scheduler = RecordingBackgroundProcessingScheduler()
        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite, repo: cloned, backgroundScheduler: scheduler
        )
        defer { harness.cleanup() }
        harness.provider.repos = [cloned, stale, excluded, uncloned]
        let completed = expectation(description: "cold processing completed")
        let recorder = BackgroundTaskCompletionRecorder()
        recorder.onComplete = { _ in completed.fulfill() }

        // No scene activation, settings refresh, or global-mode setter occurs.
        scheduler.invoke(RecordingBackgroundProcessingTask(recorder: recorder))
        await fulfillment(of: [completed], timeout: 3)

        XCTAssertEqual(recorder.values, [true])
        for id in [cloned.id, stale.id] {
            let saved = harness.provider.assistRepository(id: id)
            XCTAssertEqual(saved?.assist.health.kind, .upToDate)
            XCTAssertEqual(saved?.assist.selectedBranch, "main")
        }
        XCTAssertEqual(harness.provider.assistRepository(id: cloned.id)?.assist.networkPolicy, .wifiOnly)
        XCTAssertEqual(harness.provider.assistRepository(id: cloned.id)?.assist.powerPolicy, .externalPowerOnly)
        for id in [excluded.id, uncloned.id] {
            let saved = harness.provider.assistRepository(id: id)
            XCTAssertEqual(saved?.assist.enabled, false)
            XCTAssertEqual(saved?.assist.health, .never)
        }
    }

    @MainActor
    func testPremiumRuntimeColdLaunchRestoredEnabledNeitherRegistersOnceAndCancels() async {
        let defaultsSuite = "premium-runtime-cold-neither-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(true, forKey: "premium.automatic-sync.v1")
        defaults.set(false, forKey: "premium.automatic-pull.v1")
        defaults.set(false, forKey: "premium.automatic-push.v1")
        let scheduler = RecordingBackgroundProcessingScheduler()

        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            backgroundScheduler: scheduler
        )
        defer { harness.cleanup() }

        XCTAssertEqual(scheduler.registerCount, 1)
        XCTAssertEqual(scheduler.scheduleCount, 0)
        XCTAssertEqual(scheduler.cancelCount, 1)
        XCTAssertTrue(harness.runtime.automaticallySyncAllRepositories)
        XCTAssertFalse(harness.runtime.automaticallyPullRemoteChanges)
        XCTAssertFalse(harness.runtime.automaticallyPushLocalChanges)
    }

    @MainActor
    func testPremiumRuntimeColdLaunchFeatureGateFailsClosedWithRestoredPreference() async {
        let defaultsSuite = "premium-runtime-cold-gated-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(true, forKey: "premium.automatic-sync.v1")
        defaults.set(true, forKey: "premium.automatic-pull.v1")
        defaults.set(false, forKey: "premium.automatic-push.v1")
        let scheduler = RecordingBackgroundProcessingScheduler()

        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            assistFeatureIsEnabled: false,
            backgroundScheduler: scheduler
        )
        defer { harness.cleanup() }

        XCTAssertEqual(scheduler.registerCount, 1)
        XCTAssertEqual(scheduler.scheduleCount, 0)
        XCTAssertEqual(scheduler.cancelCount, 1)

        let completed = expectation(description: "feature-gated processing task completed")
        let recorder = BackgroundTaskCompletionRecorder()
        recorder.onComplete = { _ in completed.fulfill() }
        scheduler.invoke(RecordingBackgroundProcessingTask(recorder: recorder))
        await fulfillment(of: [completed], timeout: 2)
        await harness.runtime.reconcileForeground()

        XCTAssertEqual(recorder.values, [false])
        XCTAssertEqual(scheduler.registerCount, 1)
        XCTAssertEqual(scheduler.scheduleCount, 0)
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 0)
        XCTAssertEqual(harness.repository.pullPlanCallCount, 0)
        XCTAssertTrue(harness.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testPremiumRuntimeAutomaticSyncSummaryUsesCurrentHealthNotStaleEnrollmentFailure() async {
        var attention = RepoConfig(
            repoURL: "owner/attention", branch: "main", authorName: "One",
            authorEmail: "one@example.com", vaultFolderName: "attention"
        )
        attention.assist = RepoAssistSettings(
            enabled: true,
            health: RepoAssistHealth(kind: .attention, attention: .localChanges),
            enrollmentStatus: .enrolled
        )
        var failed = RepoConfig(
            repoURL: "owner/failed", branch: "main", authorName: "One",
            authorEmail: "one@example.com", vaultFolderName: "failed"
        )
        failed.assist = RepoAssistSettings(
            enabled: true,
            health: RepoAssistHealth(kind: .failed, attention: .failed),
            enrollmentStatus: .enrolled
        )
        var staleEnrollmentFailure = RepoConfig(
            repoURL: "owner/stale", branch: "main", authorName: "One",
            authorEmail: "one@example.com", vaultFolderName: "stale"
        )
        staleEnrollmentFailure.assist = RepoAssistSettings(
            enabled: true,
            health: RepoAssistHealth(kind: .upToDate),
            enrollmentStatus: .failed
        )
        let harness = await PremiumRuntimeTestHarness.make(
            repo: attention,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        harness.provider.repos = [attention, failed, staleEnrollmentFailure]

        XCTAssertEqual(harness.runtime.automaticSyncSummary.failed, 2)

        harness.provider.repos = [staleEnrollmentFailure]
        XCTAssertEqual(harness.runtime.automaticSyncSummary.failed, 0)
    }

    @MainActor
    func testPremiumRuntimeMigratesInstallationScopedPreferencesAndMaterializesPullOn() async {
        let defaultsSuite = "premium-runtime-migration-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        let installationID = UUID()
        defaults.set(installationID.uuidString, forKey: "premium.installation-id.v1")
        defaults.set(true, forKey: "premium.automatic-sync.v1.\(installationID.uuidString)")
        // No installation-scoped pull key: an enabled legacy install must
        // materialize the historical pull-only default under the fixed key.

        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }

        XCTAssertTrue(harness.runtime.automaticallySyncAllRepositories)
        XCTAssertTrue(harness.runtime.automaticallyPullRemoteChanges)
        XCTAssertFalse(harness.runtime.automaticallyPushLocalChanges)
        XCTAssertTrue(defaults.bool(forKey: "premium.automatic-pull.v1"),
                      "The pull-only default is materialized under the fixed key")
        XCTAssertTrue(defaults.bool(forKey: "premium.automatic-sync.v1"),
                      "The legacy value is adopted under the fixed key")

        harness.runtime.setAutomaticallyPullRemoteChanges(false)
        let restored = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        XCTAssertFalse(restored.runtime.automaticallyPullRemoteChanges, "Explicit pull-off must survive relaunch")
        XCTAssertFalse(restored.runtime.automaticallyPushLocalChanges)
        restored.cleanup()
    }

    @MainActor
    func testPremiumRuntimeRelaunchPreservesEnabledNeitherMode() async {
        let harness = await PremiumRuntimeTestHarness.make(
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        harness.runtime.setAutomaticallyPullRemoteChanges(false)
        XCTAssertTrue(harness.runtime.automaticallySyncAllRepositories)
        XCTAssertFalse(harness.runtime.automaticallyPullRemoteChanges)
        XCTAssertFalse(harness.runtime.automaticallyPushLocalChanges)

        let restored = await PremiumRuntimeTestHarness.make(
            defaultsSuite: harness.defaultsSuite,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        XCTAssertTrue(restored.runtime.automaticallySyncAllRepositories)
        XCTAssertFalse(restored.runtime.automaticallyPullRemoteChanges)
        XCTAssertFalse(restored.runtime.automaticallyPushLocalChanges)
        restored.cleanup()
    }

    @MainActor
    func testPremiumRuntimeSchedulesProcessingWithEitherAutomaticActionAndReschedulesAfterInvocation() async {
        var repo = RepoConfig(
            repoURL: "owner/repo", branch: "main", authorName: "One",
            authorEmail: "one@example.com", vaultFolderName: "one"
        )
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        repo.assist = RepoAssistSettings(enabled: true, channel: "channel_12345678", selectedBranch: "main")
        let scheduler = RecordingBackgroundProcessingScheduler()
        let harness = await PremiumRuntimeTestHarness.make(
            repo: repo, backgroundScheduler: scheduler
        )
        defer { harness.cleanup() }

        XCTAssertEqual(scheduler.registerCount, 1)
        XCTAssertEqual(scheduler.scheduleCount, 0)

        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        XCTAssertTrue(harness.runtime.automaticallyPullRemoteChanges)
        XCTAssertGreaterThanOrEqual(scheduler.scheduleCount, 1, "Automatic pull receives discretionary processing opportunities")

        let cancelsBeforePullOff = scheduler.cancelCount
        harness.runtime.setAutomaticallyPullRemoteChanges(false)
        XCTAssertGreaterThan(scheduler.cancelCount, cancelsBeforePullOff)

        let schedulesBeforePushOn = scheduler.scheduleCount
        harness.runtime.setAutomaticallyPushLocalChanges(true)
        XCTAssertFalse(harness.runtime.automaticallyPullRemoteChanges)
        XCTAssertGreaterThan(scheduler.scheduleCount, schedulesBeforePushOn, "Push-only mode receives discretionary processing opportunities")

        let scheduledBeforeInvocation = scheduler.scheduleCount
        let completed = expectation(description: "processing task completed")
        let completionRecorder = BackgroundTaskCompletionRecorder()
        completionRecorder.onComplete = { _ in completed.fulfill() }
        var task: RecordingBackgroundProcessingTask? = RecordingBackgroundProcessingTask(recorder: completionRecorder)
        weak var retainedTask = task
        scheduler.invoke(task!)
        task = nil
        XCTAssertNotNil(retainedTask, "Runtime must retain the wrapper while work is active")
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(completionRecorder.values, [true])
        XCTAssertNil(retainedTask, "Completion must release the wrapper and its expiration closure")
        XCTAssertGreaterThan(scheduler.scheduleCount, scheduledBeforeInvocation, "Each invocation requests another best-effort opportunity")
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 0, "Push-only processing must never enter pull checkout")
        XCTAssertGreaterThan(harness.repository.pullPlanCallCount, 0, "Push-only processing still validates remote state")

        harness.runtime.setAutomaticallyPushLocalChanges(false)
        XCTAssertGreaterThanOrEqual(scheduler.cancelCount, 1)
    }

    @MainActor
    func testPremiumRuntimeStaleProcessingInvocationRunsNoGitWhenBothActionsAreOff() async {
        let scheduler = RecordingBackgroundProcessingScheduler()
        let harness = await PremiumRuntimeTestHarness.make(
            backgroundScheduler: scheduler
        )
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        harness.runtime.setAutomaticallyPullRemoteChanges(false)
        XCTAssertFalse(harness.runtime.automaticallyPushLocalChanges)

        let completed = expectation(description: "stale processing task completed")
        let recorder = BackgroundTaskCompletionRecorder()
        recorder.onComplete = { _ in completed.fulfill() }
        scheduler.invoke(RecordingBackgroundProcessingTask(recorder: recorder))
        await fulfillment(of: [completed], timeout: 2)

        XCTAssertEqual(recorder.values, [true])
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 0)
        XCTAssertEqual(harness.repository.pullPlanCallCount, 0)
        XCTAssertTrue(harness.repository.stagedPaths.isEmpty)
        XCTAssertTrue(harness.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testPremiumBackgroundProcessingExecutionRetainsWrapperAndExpiresExactlyOnceWhileBlocked() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let provider = FakeAssistRepositoryProvider(repo: fixture.repoConfig, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        let started = expectation(description: "processing operation started")
        let bodyReturned = expectation(description: "processing operation returned after cancellation")
        let completed = expectation(description: "expiration completed task")
        let gate = AsyncGate()
        let recorder = BackgroundTaskCompletionRecorder()
        recorder.onComplete = { _ in completed.fulfill() }
        var backgroundTask: RecordingBackgroundProcessingTask? = RecordingBackgroundProcessingTask(recorder: recorder)
        weak var retainedBackgroundTask = backgroundTask
        var execution: PremiumBackgroundProcessingExecution? = PremiumBackgroundProcessingExecution(
            task: backgroundTask!, coordinator: coordinator
        )
        weak var retainedExecution = execution
        let expiration = backgroundTask?.expirationHandler
        execution?.start {
            started.fulfill()
            await gate.wait()
            bodyReturned.fulfill()
            return true
        }
        execution = nil
        backgroundTask = nil

        await fulfillment(of: [started], timeout: 2)
        XCTAssertNotNil(retainedExecution)
        XCTAssertNotNil(retainedBackgroundTask, "Execution must retain the production wrapper while work is blocked")
        expiration?()
        expiration?()
        await fulfillment(of: [completed], timeout: 1)
        XCTAssertEqual(recorder.values, [false], "Expiration completes false exactly once")
        XCTAssertNil(retainedBackgroundTask, "Expiration releases the wrapper without waiting for blocked work")

        await gate.open()
        await fulfillment(of: [bodyReturned], timeout: 2)
        await Task.yield()
        XCTAssertEqual(recorder.values, [false], "Late operation completion must not complete the BG task again")
        XCTAssertNil(retainedExecution, "Completion breaks the operation retention cycle")
    }

    @MainActor
    func testPremiumRuntimeGlobalDisableClearsPublishingConsentAcrossRelaunchAndReenable() async {
        let harness = await PremiumRuntimeTestHarness.make(
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        XCTAssertTrue(harness.runtime.automaticallyPullRemoteChanges)
        harness.runtime.setAutomaticallyPushLocalChanges(true)
        XCTAssertTrue(harness.runtime.automaticallyPushLocalChanges)

        await harness.runtime.setAutomaticallySyncAllRepositories(false)
        XCTAssertFalse(harness.runtime.automaticallyPullRemoteChanges)
        XCTAssertFalse(harness.runtime.automaticallyPushLocalChanges)

        let relaunched = await PremiumRuntimeTestHarness.make(
            defaultsSuite: harness.defaultsSuite,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        XCTAssertFalse(relaunched.runtime.automaticallyPullRemoteChanges)
        XCTAssertFalse(relaunched.runtime.automaticallyPushLocalChanges)
        await relaunched.runtime.setAutomaticallySyncAllRepositories(true)
        XCTAssertTrue(relaunched.runtime.automaticallyPullRemoteChanges, "A fresh activation restores the safe pull-only default")
        XCTAssertFalse(relaunched.runtime.automaticallyPushLocalChanges, "Re-enabling pull automation requires fresh publishing consent")
        relaunched.cleanup()
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(10),
        condition: @escaping @MainActor () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() && clock.now < deadline {
            // Yield alone can immediately reselect this higher-priority test
            // task and starve the utility-priority status scan on hosted CI.
            // Suspend briefly; retain the same deadline and actual predicate.
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Timed out waiting for asynchronous condition")
    }

    @MainActor
    func testPremiumRuntimeRepositoryRemovalCancelsProviderFlightWithoutChannel() async throws {
        let gate = AsyncGate()
        let commit = String(repeating: "1", count: 40)
        let repository = FakeGitRepository(
            repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: commit, changeCount: 0)
        )
        repository.executePullOnlyGate = gate
        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = commit
        repo.assist = RepoAssistSettings(enabled: true, channel: nil, selectedBranch: "main")
        let persistenceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-removal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: persistenceURL) }
        let provider = AppState(
            gitRepositoryFactory: { _ in repository },
            reposFileURL: persistenceURL,
            loadPersistedState: false
        )
        provider.repos = [repo]
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        let defaultsSuite = "provider-removal-runtime-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        let runtime = PremiumRuntime(
            coordinator: coordinator,
            repositoryProvider: provider,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler(),
            assistFeatureIsEnabled: { true },
            defaults: defaults
        )
        _ = runtime
        // This test drives the coordinator directly; select pull explicitly
        // because the production runtime correctly restores both actions off
        // while global Background Sync is disabled.
        coordinator.setAutomaticallyPullRemoteChanges(true)

        let flight = Task { @MainActor in await coordinator.reconcile(repoID: repo.id) }
        await waitUntil { repository.executePullOnlyCallCount == 1 }
        let removal = Task { @MainActor in await provider.removeRepo(id: repo.id) }
        await Task.yield()
        await gate.open()
        await removal.value

        let result = await flight.value
        XCTAssertEqual(result, .deferred("Cancelled"))
        XCTAssertNil(provider.repo(id: repo.id))
    }

    @MainActor
    func testPremiumRuntimeForegroundCancellationPropagatesToCoordinatorFlight() async {
        let gate = AsyncGate()
        let commit = String(repeating: "1", count: 40)
        let repository = FakeGitRepository(
            repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: commit, changeCount: 0)
        )
        repository.executePullOnlyGate = gate
        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = commit
        repo.assist = RepoAssistSettings(enabled: true, channel: nil, selectedBranch: "main")
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        let defaultsSuite = "foreground-cancel-runtime-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        let runtime = PremiumRuntime(
            coordinator: coordinator,
            repositoryProvider: provider,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler(),
            assistFeatureIsEnabled: { true },
            defaults: defaults
        )
        // This test drives the coordinator directly rather than enabling the
        // runtime's global mode, so opt into the pull action under test.
        coordinator.setAutomaticallyPullRemoteChanges(true)

        let foreground = Task { @MainActor in await coordinator.reconcileForeground() }
        await waitUntil { repository.executePullOnlyCallCount == 1 }
        runtime.cancelForegroundReconciliation()
        await gate.open()

        let results = await foreground.value
        XCTAssertEqual(results[repo.id], .deferred("Cancelled"))
        XCTAssertEqual(provider.repo.assist.health, .never)
    }

    @MainActor
    func testPushTimeoutCannotCancelForegroundFlightItJoined() async {
        let gate = AsyncGate()
        let commit = String(repeating: "1", count: 40)
        let repository = FakeGitRepository(
            repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: commit, changeCount: 0)
        )
        repository.executePullOnlyGate = gate
        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = commit
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        coordinator.setAutomaticallyPullRemoteChanges(true)

        let foreground = Task { @MainActor in await coordinator.reconcileForeground() }
        await waitUntil { repository.executePullOnlyCallCount == 1 }
        let push = Task { @MainActor in
            await coordinator.reconcilePush(repoIDs: [repo.id], hintID: "joined-push")
        }
        for _ in 0..<10 { await Task.yield() }

        coordinator.cancelPush(hintID: "joined-push")
        await gate.open()

        let foregroundResults = await foreground.value
        let foregroundResult = foregroundResults[repo.id]
        let pushResult = await push.value
        guard let foregroundResult, case .completed = foregroundResult else {
            return XCTFail("Push timeout cancelled pre-existing foreground work: \(String(describing: foregroundResult))")
        }
        XCTAssertEqual(pushResult, foregroundResult)
        XCTAssertEqual(repository.executePullOnlyCallCount, 1)
    }

    @MainActor
    func testForegroundSceneLifecyclePreservesReconciliationThroughInactiveBounce() async {
        var repo = RepoConfig(
            repoURL: "owner/repo", branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: "scene-bounce"
        )
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        let harness = await PremiumRuntimeTestHarness.make(
            repo: repo, backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        let lifecycle = ForegroundSyncLifecycle(runtime: harness.runtime)
        defer { lifecycle.scenePhaseChanged(to: .background); harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        let gate = AsyncGate()
        harness.repository.executePullOnlyGate = gate

        // Drive the same scene interface used by Sync_mdApp, not just the
        // runtime entry point that previously bypassed production cancellation.
        lifecycle.scenePhaseChanged(to: .active)
        await waitUntil { harness.repository.executePullOnlyCallCount == 1 }
        lifecycle.scenePhaseChanged(to: .inactive)
        lifecycle.scenePhaseChanged(to: .active)
        await gate.open()
        await waitUntil { harness.provider.repo.assist.health.kind == .upToDate }

        XCTAssertEqual(harness.provider.repo.assist.health.kind, .upToDate)
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 1,
                       "A transient inactive bounce must finish the original pass, not cancel and refetch")
        lifecycle.scenePhaseChanged(to: .active)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(harness.repository.pullPlanCallCount, 1, "A completed bounce still respects the runtime cooldown")
    }

    @MainActor
    func testForegroundSceneLifecycleExpiredBackgroundTimeCancelsAndActivationRetries() async {
        var repo = RepoConfig(
            repoURL: "owner/repo", branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: "scene-background"
        )
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        let harness = await PremiumRuntimeTestHarness.make(
            repo: repo, backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        let time = FakeForegroundBackgroundTime()
        let lifecycle = ForegroundSyncLifecycle(runtime: harness.runtime, backgroundTime: time)
        defer { lifecycle.scenePhaseChanged(to: .background); harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        let gate = AsyncGate()
        harness.repository.executePullOnlyGate = gate

        lifecycle.scenePhaseChanged(to: .active)
        await waitUntil { harness.repository.executePullOnlyCallCount == 1 }
        lifecycle.scenePhaseChanged(to: .background)
        XCTAssertEqual(time.beginCount, 1, "A running pass asks iOS for time instead of being cancelled")
        time.expire()
        lifecycle.scenePhaseChanged(to: .active)
        await gate.open()
        await waitUntil { harness.provider.repo.assist.health.kind == .upToDate }

        XCTAssertEqual(harness.provider.repo.assist.health.kind, .upToDate)
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 2,
                       "Expiry cancels the old flight; the next activation retries after it unwinds")
    }

    @MainActor
    func testForegroundSceneLifecycleBackgroundLetsRunningPullFinishThenEndsBackgroundTime() async {
        var repo = RepoConfig(
            repoURL: "owner/repo", branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: "scene-finish"
        )
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        let harness = await PremiumRuntimeTestHarness.make(
            repo: repo, backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        let time = FakeForegroundBackgroundTime()
        let lifecycle = ForegroundSyncLifecycle(runtime: harness.runtime, backgroundTime: time)
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        let gate = AsyncGate()
        harness.repository.executePullOnlyGate = gate

        lifecycle.scenePhaseChanged(to: .active)
        await waitUntil { harness.repository.executePullOnlyCallCount == 1 }
        lifecycle.scenePhaseChanged(to: .background)
        XCTAssertEqual(time.beginCount, 1)
        XCTAssertEqual(time.endCount, 0, "Background time is held while the pull runs")

        await gate.open()
        await waitUntil { harness.provider.repo.assist.health.kind == .upToDate }
        await waitUntil { time.endCount == 1 }
        XCTAssertEqual(harness.provider.repo.assist.health.kind, .upToDate,
                       "The pull finished after the app left the foreground")
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 1, "Never cancelled or restarted")
        XCTAssertEqual(time.endCount, 1)
    }

    @MainActor
    func testForegroundSceneLifecycleBackgroundWithoutRunningPassAsksForNoTime() async {
        let harness = await PremiumRuntimeTestHarness.make(
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        let time = FakeForegroundBackgroundTime()
        let lifecycle = ForegroundSyncLifecycle(runtime: harness.runtime, backgroundTime: time)
        lifecycle.scenePhaseChanged(to: .background)
        XCTAssertEqual(time.beginCount, 0)
    }

    @MainActor
    func testEnteringBackgroundRequestsNextScheduledRun() async {
        let scheduler = RecordingBackgroundProcessingScheduler()
        let harness = await PremiumRuntimeTestHarness.make(backgroundScheduler: scheduler)
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        let before = scheduler.scheduleCount
        harness.runtime.applicationDidEnterBackground()
        XCTAssertEqual(scheduler.scheduleCount, before + 1)
    }

    @MainActor
    func testScheduledRunReschedulesAfterSuccessFailureAndExpiry() async {
        var repo = RepoConfig(
            repoURL: "owner/repo", branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: "reschedule"
        )
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        let scheduler = RecordingBackgroundProcessingScheduler()
        let harness = await PremiumRuntimeTestHarness.make(repo: repo, backgroundScheduler: scheduler)
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        let remote = String(repeating: "b", count: 40)
        harness.repository.pullPlanResult = PullPlan(
            action: .fastForward, branch: "main",
            localCommitSHA: String(repeating: "1", count: 40), remoteCommitSHA: remote,
            hasLocalChanges: false, aheadBy: 0, behindBy: 1
        )

        // Success: pulls, completes true, requests the next run at start and end.
        harness.repository.pullResult = .success(LocalPullResult(updated: true, newCommitSHA: remote))
        var before = scheduler.scheduleCount
        var recorder = BackgroundTaskCompletionRecorder()
        var task = RecordingBackgroundProcessingTask(recorder: recorder)
        scheduler.invoke(task)
        await waitUntil { !recorder.values.isEmpty }
        await waitUntil { scheduler.scheduleCount >= before + 2 }
        XCTAssertEqual(recorder.values, [true])
        XCTAssertGreaterThanOrEqual(scheduler.scheduleCount, before + 2)
        XCTAssertEqual(harness.provider.repo.gitState.commitSHA, remote, "Remote commit reached the vault")

        // Failure: completes false and still requests the next run.
        struct Boom: Error {}
        harness.repository.pullResult = .failure(Boom())
        harness.repository.pullPlanResult = PullPlan(
            action: .fastForward, branch: "main",
            localCommitSHA: remote, remoteCommitSHA: String(repeating: "c", count: 40),
            hasLocalChanges: false, aheadBy: 0, behindBy: 1
        )
        before = scheduler.scheduleCount
        recorder = BackgroundTaskCompletionRecorder()
        task = RecordingBackgroundProcessingTask(recorder: recorder)
        scheduler.invoke(task)
        await waitUntil { !recorder.values.isEmpty }
        await waitUntil { scheduler.scheduleCount >= before + 2 }
        XCTAssertEqual(recorder.values, [false])
        XCTAssertGreaterThanOrEqual(scheduler.scheduleCount, before + 2)
        XCTAssertEqual(BackgroundSyncRunStore.shared.lastBackgroundRun?.trigger, .scheduled)

        // Expiry: the pass is blocked; iOS takes the time back.
        let gate = AsyncGate()
        harness.repository.pullResult = .success(LocalPullResult(updated: true, newCommitSHA: remote))
        harness.repository.executePullOnlyGate = gate
        before = scheduler.scheduleCount
        let calls = harness.repository.executePullOnlyCallCount
        recorder = BackgroundTaskCompletionRecorder()
        task = RecordingBackgroundProcessingTask(recorder: recorder)
        scheduler.invoke(task)
        await waitUntil { harness.repository.executePullOnlyCallCount == calls + 1 }
        task.expirationHandler?()
        XCTAssertEqual(recorder.values, [false])
        XCTAssertGreaterThanOrEqual(scheduler.scheduleCount, before + 2, "Expiry still leaves the next run requested")
        XCTAssertFalse(UserDefaults(suiteName: harness.defaultsSuite)!.bool(forKey: PremiumRuntime.automaticPassInFlightKey))
        await gate.open()
    }

    @MainActor
    func testBackgroundProcessingGoesToLongestWaitingRepositoriesFirst() {
        func repo(_ name: String, attempted: Date?) -> RepoConfig {
            var r = RepoConfig(repoURL: "o/\(name)", branch: "main", authorName: "T",
                               authorEmail: "t@example.com", vaultFolderName: name)
            r.assist.health = .init(kind: .upToDate, lastAttemptDate: attempted)
            return r
        }
        let now = Date()
        let ordered = BackgroundSyncCoordinator.leastRecentlyAttemptedFirst([
            repo("recent", attempted: now),
            repo("never", attempted: nil),
            repo("old", attempted: now.addingTimeInterval(-86_400)),
        ])
        XCTAssertEqual(ordered.map(\.vaultFolderName), ["never", "old", "recent"])
    }

    func testBackgroundSyncBlockerReportsRefreshOffRestrictedAndLowPower() {
        XCTAssertNil(BackgroundSyncBlocker.current(refreshStatus: .available, lowPowerMode: false))
        XCTAssertEqual(BackgroundSyncBlocker.current(refreshStatus: .denied, lowPowerMode: false), .backgroundAppRefreshOff)
        XCTAssertEqual(BackgroundSyncBlocker.current(refreshStatus: .denied, lowPowerMode: true), .backgroundAppRefreshOff)
        XCTAssertEqual(BackgroundSyncBlocker.current(refreshStatus: .restricted, lowPowerMode: false), .backgroundAppRefreshRestricted)
        XCTAssertEqual(BackgroundSyncBlocker.current(refreshStatus: .available, lowPowerMode: true), .lowPowerMode)
        XCTAssertTrue(BackgroundSyncBlocker.backgroundAppRefreshOff.canOpenSettings)
        XCTAssertFalse(BackgroundSyncBlocker.lowPowerMode.canOpenSettings)
    }

    @MainActor
    func testRunStoreLastBackgroundRunIgnoresForegroundPasses() {
        let suite = "run-store-\(UUID().uuidString)"
        let store = BackgroundSyncRunStore(defaults: UserDefaults(suiteName: suite)!)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        XCTAssertNil(store.lastBackgroundRun)
        store.record(.init(date: Date(), trigger: .scheduled, duration: 1, budget: 30, outcomes: []))
        store.record(.init(date: Date(), trigger: .foreground, duration: 1, budget: nil, outcomes: []))
        XCTAssertEqual(store.lastBackgroundRun?.trigger, .scheduled)
    }

    @MainActor
    func testForegroundSceneLifecycleInactiveAndBackgroundLaunchDoNotStartForegroundGit() async {
        var repo = RepoConfig(
            repoURL: "owner/repo", branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: "scene-cold-launch"
        )
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        let harness = await PremiumRuntimeTestHarness.make(
            repo: repo, backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        let lifecycle = ForegroundSyncLifecycle(runtime: harness.runtime)
        defer { lifecycle.scenePhaseChanged(to: .background); harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)

        lifecycle.scenePhaseChanged(to: .inactive)
        lifecycle.scenePhaseChanged(to: .background)
        for _ in 0..<10 { await Task.yield() }

        XCTAssertEqual(harness.repository.pullPlanCallCount, 0)
        XCTAssertEqual(harness.provider.repo.assist.health, .never)
        lifecycle.scenePhaseChanged(to: .active)
        await waitUntil { harness.provider.repo.assist.health.kind == .upToDate }
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 1)
    }

    @MainActor
    func testConcurrentForegroundReconciliationsCoalesceIntoOnePass() async {
        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        let harness = await PremiumRuntimeTestHarness.make(
            repo: repo,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)

        async let first = harness.runtime.reconcileForeground()
        async let second = harness.runtime.reconcileForeground()
        _ = await (first, second)
        XCTAssertEqual(harness.repository.pullPlanCallCount, 1,
                       "Overlapping activations coalesce into the running pass instead of cancelling and restarting")
    }

    // MARK: Issue #111: crash-loop guard for automatic sync

    @MainActor
    func testAutomaticSyncPausesAfterLaunchFollowingCrashDuringAutomaticPass() async {
        let defaultsSuite = "premium-runtime-crash-pause-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(true, forKey: "premium.automatic-sync.v1")
        defaults.set(true, forKey: "premium.automatic-pull.v1")
        // The previous process died while an automatic pass was running.
        defaults.set(true, forKey: PremiumRuntime.automaticPassInFlightKey)
        defaults.set(PremiumRuntimeTestHarness.appVersion, forKey: PremiumRuntime.automaticPassVersionKey)
        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        repo.assist = RepoAssistSettings(enabled: true, channel: "channel_12345678", selectedBranch: "main")
        let scheduler = RecordingBackgroundProcessingScheduler()

        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            repo: repo,
            backgroundScheduler: scheduler
        )
        defer { harness.cleanup() }

        XCTAssertTrue(harness.runtime.automaticSyncPausedAfterCrash)
        XCTAssertTrue(harness.runtime.showsAutomaticSyncPausedNotice)
        XCTAssertFalse(defaults.bool(forKey: PremiumRuntime.automaticPassInFlightKey))
        XCTAssertEqual(scheduler.scheduleCount, 0, "A paused installation must not schedule background work")
        XCTAssertTrue(harness.runtime.automaticallySyncAllRepositories, "The person's preference is kept")

        await harness.runtime.reconcileForeground()
        XCTAssertEqual(harness.repository.pullPlanCallCount, 0)
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 0)

        // A second launch while still paused stays paused without re-announcing.
        let relaunch = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            repo: repo,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        XCTAssertTrue(relaunch.runtime.automaticSyncPausedAfterCrash)
        XCTAssertFalse(relaunch.runtime.showsAutomaticSyncPausedNotice)
        await relaunch.runtime.reconcileForeground()
        XCTAssertEqual(relaunch.repository.pullPlanCallCount, 0)
    }

    @MainActor
    func testResumingAfterCrashPauseRunsAutomaticSyncAndClearsMarker() async {
        let defaultsSuite = "premium-runtime-crash-resume-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(true, forKey: "premium.automatic-sync.v1")
        defaults.set(true, forKey: "premium.automatic-pull.v1")
        defaults.set(true, forKey: PremiumRuntime.automaticPassInFlightKey)
        defaults.set(PremiumRuntimeTestHarness.appVersion, forKey: PremiumRuntime.automaticPassVersionKey)
        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        repo.assist = RepoAssistSettings(enabled: true, channel: "channel_12345678", selectedBranch: "main")
        let scheduler = RecordingBackgroundProcessingScheduler()
        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            repo: repo,
            backgroundScheduler: scheduler
        )
        defer { harness.cleanup() }
        XCTAssertTrue(harness.runtime.automaticSyncPausedAfterCrash)

        await harness.runtime.resumeAutomaticSyncAfterCrash()

        XCTAssertFalse(harness.runtime.automaticSyncPausedAfterCrash)
        XCTAssertFalse(harness.runtime.showsAutomaticSyncPausedNotice)
        XCTAssertFalse(defaults.bool(forKey: PremiumRuntime.automaticSyncPausedAfterCrashKey))
        XCTAssertGreaterThanOrEqual(harness.repository.pullPlanCallCount, 1)
        XCTAssertGreaterThanOrEqual(scheduler.scheduleCount, 1)
        XCTAssertFalse(defaults.bool(forKey: PremiumRuntime.automaticPassInFlightKey),
                       "A pass that returns removes its in-flight marker")

        // A normal launch after a completed pass is not paused.
        let relaunch = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            repo: repo,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        XCTAssertFalse(relaunch.runtime.automaticSyncPausedAfterCrash)
        XCTAssertFalse(relaunch.runtime.showsAutomaticSyncPausedNotice)
    }

    /// A pass the scene cancelled by going to the background can stay stuck in
    /// libgit2 until iOS suspends and kills the app. That is not a crash.
    @MainActor
    func testBackgroundedAutomaticPassDoesNotPauseNextLaunch() async {
        let defaultsSuite = "premium-runtime-crash-backgrounded-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            repo: repo,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        let time = FakeForegroundBackgroundTime()
        let lifecycle = ForegroundSyncLifecycle(runtime: harness.runtime, backgroundTime: time)
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        let gate = AsyncGate()
        harness.repository.executePullOnlyGate = gate

        lifecycle.scenePhaseChanged(to: .active)
        await waitUntil { harness.repository.executePullOnlyCallCount == 1 }
        XCTAssertTrue(defaults.bool(forKey: PremiumRuntime.automaticPassInFlightKey),
                      "A running automatic pass holds the marker")

        // Backgrounded while Git work is still blocked, and iOS then takes
        // the background time back: iOS may suspend and later kill the
        // process before the pass returns.
        lifecycle.scenePhaseChanged(to: .background)
        time.expire()
        XCTAssertFalse(defaults.bool(forKey: PremiumRuntime.automaticPassInFlightKey))

        let relaunch = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            repo: repo,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        XCTAssertFalse(relaunch.runtime.automaticSyncPausedAfterCrash)
        XCTAssertFalse(relaunch.runtime.showsAutomaticSyncPausedNotice)
        await gate.open()
    }

    @MainActor
    func testExpiredBackgroundProcessingPassDoesNotPauseNextLaunch() async {
        let defaultsSuite = "premium-runtime-crash-bgtask-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        let scheduler = RecordingBackgroundProcessingScheduler()
        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            repo: repo,
            backgroundScheduler: scheduler
        )
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        let gate = AsyncGate()
        harness.repository.executePullOnlyGate = gate

        let task = RecordingBackgroundProcessingTask()
        scheduler.invoke(task)
        await waitUntil { harness.repository.executePullOnlyCallCount == 1 }
        XCTAssertTrue(defaults.bool(forKey: PremiumRuntime.automaticPassInFlightKey))

        task.expirationHandler?()
        XCTAssertFalse(defaults.bool(forKey: PremiumRuntime.automaticPassInFlightKey),
                       "An expired BGTask is an interruption, not a crash")

        let relaunch = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            repo: repo,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        XCTAssertFalse(relaunch.runtime.automaticSyncPausedAfterCrash)
        await gate.open()
    }

    @MainActor
    func testTurningOffBackgroundSyncClearsCrashPause() async {
        let defaultsSuite = "premium-runtime-crash-off-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(true, forKey: "premium.automatic-sync.v1")
        defaults.set(true, forKey: "premium.automatic-pull.v1")
        defaults.set(true, forKey: PremiumRuntime.automaticPassInFlightKey)
        defaults.set(PremiumRuntimeTestHarness.appVersion, forKey: PremiumRuntime.automaticPassVersionKey)
        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        XCTAssertTrue(harness.runtime.automaticSyncPausedAfterCrash)

        await harness.runtime.setAutomaticallySyncAllRepositories(false)

        XCTAssertFalse(harness.runtime.automaticSyncPausedAfterCrash)
        XCTAssertFalse(harness.runtime.showsAutomaticSyncPausedNotice)
        XCTAssertFalse(defaults.bool(forKey: PremiumRuntime.automaticSyncPausedAfterCrashKey))
    }

    /// A pause stored by an older version is lifted once, so an update with the
    /// fix restarts sync; a crash in the new version pauses it again (issue #518).
    @MainActor
    func testCrashPauseIsLiftedOncePerAppVersion() async {
        let defaultsSuite = "premium-runtime-crash-update-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuite) }
        defaults.set(true, forKey: "premium.automatic-sync.v1")
        defaults.set(true, forKey: "premium.automatic-pull.v1")
        // As 3.0.8 and older stored it: paused, with no version.
        defaults.set(true, forKey: PremiumRuntime.automaticSyncPausedAfterCrashKey)
        func launch(_ version: String) async -> PremiumRuntime {
            await PremiumRuntimeTestHarness.make(
                defaultsSuite: defaultsSuite,
                backgroundScheduler: NoopPremiumBackgroundProcessingScheduler(),
                appVersion: version
            ).runtime
        }

        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        let first = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            repo: repo,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler(),
            appVersion: "3.1.0"
        )
        let updated = first.runtime
        XCTAssertFalse(updated.automaticSyncPausedAfterCrash)
        await updated.reconcileForeground()
        XCTAssertEqual(first.repository.executePullOnlyCallCount, 1, "Sync runs again without a tap")
        XCTAssertFalse(updated.showsAutomaticSyncPausedNotice)

        defaults.set(true, forKey: PremiumRuntime.automaticPassInFlightKey)
        defaults.set("3.1.0", forKey: PremiumRuntime.automaticPassVersionKey)
        let crashedAgain = await launch("3.1.0")
        XCTAssertTrue(crashedAgain.automaticSyncPausedAfterCrash)
        let sameVersion = await launch("3.1.0")
        XCTAssertTrue(sameVersion.automaticSyncPausedAfterCrash, "Not lifted again in the same version")
        let nextVersion = await launch("3.1.1")
        XCTAssertFalse(nextVersion.automaticSyncPausedAfterCrash)
    }

    /// Installing an update can end the app mid-pass, and the old version's
    /// marker says nothing about the new one.
    @MainActor
    func testMarkerLeftByOlderVersionDoesNotPause() async {
        let defaultsSuite = "premium-runtime-crash-old-marker-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(true, forKey: "premium.automatic-sync.v1")
        defaults.set(true, forKey: PremiumRuntime.automaticPassInFlightKey)
        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite, backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        XCTAssertFalse(harness.runtime.automaticSyncPausedAfterCrash)
        XCTAssertFalse(defaults.bool(forKey: PremiumRuntime.automaticPassInFlightKey))
    }

    @MainActor
    func testInFlightMarkerDoesNotPauseWhenBackgroundSyncIsOff() async {
        let defaultsSuite = "premium-runtime-crash-disabled-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(false, forKey: "premium.automatic-sync.v1")
        defaults.set(true, forKey: PremiumRuntime.automaticPassInFlightKey)
        defaults.set(PremiumRuntimeTestHarness.appVersion, forKey: PremiumRuntime.automaticPassVersionKey)
        let harness = await PremiumRuntimeTestHarness.make(
            defaultsSuite: defaultsSuite,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }

        XCTAssertFalse(harness.runtime.automaticSyncPausedAfterCrash)
        XCTAssertFalse(harness.runtime.showsAutomaticSyncPausedNotice)
        XCTAssertFalse(defaults.bool(forKey: PremiumRuntime.automaticPassInFlightKey))
    }

    @MainActor
    func testForegroundReconciliationCooldownSuppressesBouncesButExplicitSyncBypasses() async {
        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        let harness = await PremiumRuntimeTestHarness.make(
            repo: repo,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)

        await harness.runtime.reconcileForeground()
        let afterFirstPass = harness.repository.pullPlanCallCount
        XCTAssertGreaterThanOrEqual(afterFirstPass, 1, "First activation runs a full pass")

        await harness.runtime.reconcileForeground()
        XCTAssertEqual(harness.repository.pullPlanCallCount, afterFirstPass,
                       "A scene bounce inside the cooldown must not refetch")

        await harness.runtime.reconcileNow()
        XCTAssertGreaterThan(harness.repository.pullPlanCallCount, afterFirstPass,
                             "Explicit sync bypasses the bounce cooldown")
    }

    @MainActor
    func testBackgroundCoordinatorGatesAndRecordsTypedResults() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, channel: "channel_12345678", selectedBranch: "main")
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let conditions = FakeAssistConditions(BackgroundSyncConditions(isWiFi: true, isExternalPower: true))
        let coordinator = BackgroundSyncCoordinator(repositoryProvider: provider, conditionsProvider: conditions)

        let result = await coordinator.reconcile(repoID: repo.id)
        XCTAssertEqual(result, .completed(.pullOnly(.upToDate(branch: "main", commitSHA: repo.gitState.commitSHA))))
        XCTAssertEqual(provider.repo.assist.health.kind, .upToDate)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 1)
        XCTAssertTrue(fixture.repository.stagedPaths.isEmpty)
        XCTAssertEqual(fixture.repository.commitLocalCallCount, 0)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
        XCTAssertEqual(fixture.repository.pullRebaseCallCount, 0)
        XCTAssertEqual(fixture.repository.continueRebaseCallCount, 0)
        XCTAssertEqual(fixture.repository.mergeBranchCallCount, 0)
        XCTAssertEqual(fixture.repository.completeMergeCallCount, 0)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 0)
        XCTAssertTrue(fixture.repository.pushedTagNames.isEmpty)
        XCTAssertTrue(fixture.repository.resolvedConflicts.isEmpty)

        provider.repo.assist.networkPolicy = .wifiOnly
        await conditions.set(BackgroundSyncConditions(isWiFi: false, isExternalPower: true))
        let wifiDeferred = await coordinator.reconcile(repoID: repo.id)
        XCTAssertEqual(wifiDeferred, .deferred("Waiting for Wi-Fi."))
        provider.repo.assist.networkPolicy = .any
        provider.repo.assist.selectedBranch = "notes"
        let branchResult = await coordinator.reconcile(repoID: repo.id)
        XCTAssertEqual(branchResult, .completed(.pullOnly(.wrongBranch(expected: "notes", actual: "main"))))
        XCTAssertEqual(provider.repo.assist.health.attention, .wrongBranch)

        let disabledProvider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        disabledProvider.repo.assist.enabled = false
        let disabled = BackgroundSyncCoordinator(repositoryProvider: disabledProvider, conditionsProvider: conditions)
        let disabledResult = await disabled.reconcile(repoID: repo.id)
        XCTAssertEqual(disabledResult, .ignored, "Repos opted out of Background Sync are never reconciled")
    }

    @MainActor
    func testBackgroundCoordinatorMapsAllAttentionOutcomesAndPreservesLastSuccess() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        let successDate = Date(timeIntervalSince1970: 1_700_000_000)
        repo.assist = RepoAssistSettings(
            enabled: true,
            channel: "channel_12345678",
            selectedBranch: "main",
            health: RepoAssistHealth(kind: .upToDate, lastAttemptDate: successDate, lastSuccessDate: successDate, commitSHA: repo.gitState.commitSHA)
        )
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let conditions = FakeAssistConditions(.init(isWiFi: true, isExternalPower: true))
        let coordinator = BackgroundSyncCoordinator(repositoryProvider: provider, conditionsProvider: conditions)

        let cases: [(Result<PullExecutionResult, Error>, RepoAssistAttention, RepoAssistHealthKind)] = [
            (.success(.init(plan: .init(action: .blockedByLocalChanges, branch: "main", localCommitSHA: "a", remoteCommitSHA: "b", hasLocalChanges: true, aheadBy: 0, behindBy: 1), pullResult: nil)), .localChanges, .attention),
            (.success(.init(plan: .init(action: .diverged, branch: "main", localCommitSHA: "a", remoteCommitSHA: "b", hasLocalChanges: false, aheadBy: 1, behindBy: 1), pullResult: nil)), .diverged, .attention),
            (.success(.init(plan: .init(action: .remoteBranchMissing, branch: "main", localCommitSHA: "a", remoteCommitSHA: "", hasLocalChanges: false, aheadBy: 0, behindBy: 0), pullResult: nil)), .remoteBranchMissing, .attention),
            (.failure(LocalGitError.authenticationFailed("Authentication required.")), .authenticationOrTrust, .attention),
            (.failure(LocalGitError.wrongBranch(expected: "main", actual: "notes")), .wrongBranch, .attention),
            (.failure(LocalGitError.notCloned), .unavailable, .attention),
            (.failure(LocalGitError.fetchFailed("network down")), .failed, .failed),
        ]

        for (result, attention, kind) in cases {
            fixture.repository.executePullOnlyResult = result
            _ = await coordinator.reconcile(repoID: repo.id)
            XCTAssertEqual(provider.repo.assist.health.kind, kind)
            XCTAssertEqual(provider.repo.assist.health.attention, attention)
            XCTAssertEqual(provider.repo.assist.health.lastSuccessDate, successDate)
            XCTAssertEqual(provider.repo.assist.health.commitSHA, repo.gitState.commitSHA)
        }
    }

    @MainActor
    func testBackgroundPullCancellationIsDeferredWithoutFailureOrSuccess() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        let successDate = Date(timeIntervalSince1970: 1_700_000_000)
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main", health: .init(
            kind: .upToDate, lastAttemptDate: successDate, lastSuccessDate: successDate, commitSHA: repo.gitState.commitSHA
        ))
        fixture.repository.executePullOnlyResult = .failure(CancellationError())
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(repositoryProvider: provider, conditionsProvider: PermissiveBackgroundSyncConditions())

        let disposition = await coordinator.reconcile(repoID: repo.id)

        XCTAssertEqual(disposition, .deferred(RepositoryPullResult.cancellationMessage))
        XCTAssertEqual(provider.repo.assist.health.kind, .deferred)
        XCTAssertNil(provider.repo.assist.health.attention)
        XCTAssertEqual(provider.repo.assist.health.lastSuccessDate, successDate)
        XCTAssertEqual(provider.repo.assist.health.commitSHA, repo.gitState.commitSHA)
    }

    @MainActor
    func testBackgroundCoordinatorRecordsPostUpdateHydrationAttentionWithNewSHAAndPriorSuccessDate() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        let successDate = Date(timeIntervalSince1970: 1_700_000_000)
        let newCommit = "efefefefefefefefefefefefefefefefefefefef"
        repo.assist = RepoAssistSettings(
            enabled: true,
            channel: "channel_12345678",
            selectedBranch: "main",
            health: RepoAssistHealth(
                kind: .upToDate,
                lastAttemptDate: successDate,
                lastSuccessDate: successDate,
                commitSHA: repo.gitState.commitSHA
            )
        )
        fixture.repository.pullPlanResult = PullPlan(
            action: .fastForward,
            branch: "main",
            localCommitSHA: repo.gitState.commitSHA,
            remoteCommitSHA: newCommit,
            hasLocalChanges: false,
            aheadBy: 0,
            behindBy: 1
        )
        fixture.repository.pullResult = .success(LocalPullResult(
            updated: true,
            newCommitSHA: newCommit,
            attention: .lfsHydrationBlockedByLocalChanges(path: "Manual.pdf")
        ))
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )

        let disposition = await coordinator.reconcile(repoID: repo.id)

        guard case .completed(let reconciliation) = disposition,
              case .updatedWithAttention(_, let resultSHA, _) = reconciliation.pull else {
            return XCTFail("Expected completed updated-with-attention, got \(disposition)")
        }
        XCTAssertEqual(resultSHA, newCommit)
        XCTAssertEqual(provider.repo.gitState.commitSHA, newCommit)
        XCTAssertEqual(provider.repo.assist.health.kind, .attention)
        XCTAssertEqual(provider.repo.assist.health.attention, .lfsHydration)
        XCTAssertEqual(provider.repo.assist.health.commitSHA, newCommit)
        XCTAssertEqual(provider.repo.assist.health.lastSuccessDate, successDate)
    }

    @MainActor
    func testBackgroundCoordinatorPreservesSuccessfulPullTruthWhenFollowingPushFails() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let newCommit = String(repeating: "d", count: 40)
        let completedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let initialPlan = PullPlan(
            action: .fastForward, branch: "main", localCommitSHA: repo.gitState.commitSHA,
            remoteCommitSHA: newCommit, hasLocalChanges: false, aheadBy: 0, behindBy: 1
        )
        let revalidatedPlan = PullPlan(
            action: .upToDate, branch: "main", localCommitSHA: newCommit,
            remoteCommitSHA: newCommit, hasLocalChanges: true, aheadBy: 0, behindBy: 0
        )
        fixture.repository.pullPlanResults = [initialPlan, revalidatedPlan]
        fixture.repository.pullResult = .success(LocalPullResult(updated: true, newCommitSHA: newCommit))
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: newCommit, changeCount: 1, statusEntries: [Self.stagedEntry()]
        )
        fixture.repository.commitAndPushResult = .failure(LocalGitError.pushFailed("offline"))
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions(), now: { completedAt }
        )
        coordinator.setAutomaticallyPushLocalChanges(true)

        let disposition = await coordinator.reconcile(repoID: repo.id)

        guard case .completed(let result) = disposition else { return XCTFail("Expected composite failure result") }
        XCTAssertEqual(result.outcome, .failed)
        XCTAssertTrue(result.didTransferData)
        XCTAssertEqual(result.finalLocalCommitSHA, newCommit)
        XCTAssertEqual(provider.repo.gitState.commitSHA, newCommit)
        XCTAssertEqual(provider.repo.assist.health.kind, .failed)
        XCTAssertEqual(provider.repo.assist.health.lastSuccessDate, completedAt)
    }

    @MainActor
    func testBackgroundCoordinatorKeepsMainActorResponsiveDuringGitWork() async {
        let commit = String(repeating: "1", count: 40)
        let repository = FakeGitRepository(
            repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: commit, changeCount: 0)
        )
        var repo = RepoConfig(
            repoURL: "owner/repo", branch: "main", authorName: "One",
            authorEmail: "one@example.com", vaultFolderName: "one"
        )
        repo.gitState.commitSHA = commit
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        let gitStarted = expectation(description: "detached Git work started")
        let mainActorHeartbeat = expectation(description: "main actor remained responsive")
        let releaseGitWork = DispatchSemaphore(value: 0)
        let threadProbe = SynchronousThreadProbe()
        repository.executePullOnlyStarted = {
            threadProbe.recordIsMainThread()
            gitStarted.fulfill()
            _ = releaseGitWork.wait(timeout: .now() + 5)
        }

        let flight = Task { @MainActor in
            await coordinator.reconcile(repoID: repo.id)
        }
        await fulfillment(of: [gitStarted], timeout: 2)
        XCTAssertFalse(
            threadProbe.wasMainThread,
            "Background Git work must not inherit BackgroundSyncCoordinator's main-actor executor"
        )

        DispatchQueue.main.async { mainActorHeartbeat.fulfill() }
        await fulfillment(of: [mainActorHeartbeat], timeout: 1)
        releaseGitWork.signal()

        let result = await flight.value
        XCTAssertEqual(
            result,
            .completed(.pullOnly(.upToDate(branch: "main", commitSHA: commit)))
        )
    }

    @MainActor
    func testBackgroundCoordinatorReportsActivityLifecycleAroundReconciliation() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )

        _ = await coordinator.reconcile(repoID: repo.id)

        XCTAssertEqual(provider.backgroundSyncActivityEvents.count, 2, "A completed flight must report exactly one begin/finish pair")
        XCTAssertEqual(provider.backgroundSyncActivityEvents.first?.repoID, repo.id)
        XCTAssertTrue(provider.backgroundSyncActivityEvents.first?.began == true)
        XCTAssertEqual(provider.backgroundSyncActivityEvents.last?.repoID, repo.id)
        XCTAssertTrue(provider.backgroundSyncActivityEvents.last?.began == false)
    }

    @MainActor
    func testBackgroundCoordinatorReportsActivityFinishEvenWhenFlightIsCancelledMidRun() async {
        let gate = AsyncGate()
        let commit = String(repeating: "1", count: 40)
        let repository = FakeGitRepository(
            repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: commit, changeCount: 0)
        )
        repository.executePullOnlyGate = gate
        var repo = RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One",
                              authorEmail: "one@example.com", vaultFolderName: "one")
        repo.gitState.commitSHA = commit
        repo.assist = RepoAssistSettings(enabled: true, channel: nil, selectedBranch: "main")
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        coordinator.setAutomaticallyPullRemoteChanges(true)

        let flight = Task { @MainActor in await coordinator.reconcile(repoID: repo.id) }
        await waitUntil { provider.backgroundSyncActivityEvents.count == 1 }
        XCTAssertEqual(provider.backgroundSyncActivityEvents.first?.repoID, repo.id)
        XCTAssertTrue(provider.backgroundSyncActivityEvents.first?.began == true)

        coordinator.cancel(repoID: repo.id)
        await gate.open()
        _ = await flight.value

        XCTAssertEqual(provider.backgroundSyncActivityEvents.count, 2, "Cancellation mid-run must still report the finish half of the pair")
        XCTAssertEqual(provider.backgroundSyncActivityEvents.last?.repoID, repo.id)
        XCTAssertTrue(provider.backgroundSyncActivityEvents.last?.began == false)
    }

    @MainActor
    func testAppStateRecordAssistSkipsStatusRescanWhenPassVerifiedUpToDate() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let persistenceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("record-assist-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: persistenceURL) }
        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            reposFileURL: persistenceURL,
            loadPersistedState: false
        )
        var repo = fixture.repoConfig
        repo.assist.enabled = true
        appState.repos = [repo]

        // An up-to-date pass verified freshness without touching the tree;
        // the cached status entries remain valid so no rescan may start.
        appState.recordAssist(
            result: .pullOnly(.upToDate(branch: repo.branch, commitSHA: repo.gitState.commitSHA)),
            health: RepoAssistHealth(
                kind: .upToDate,
                lastAttemptDate: Date(),
                lastSuccessDate: Date(),
                commitSHA: repo.gitState.commitSHA
            ),
            repoID: repo.id
        )
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.repository.repoInfoCallCount, 0, "An up-to-date verification must not trigger a redundant working-tree rescan")

        // A pass that pulled new commits changed the tree and must rescan.
        let newSHA = String(repeating: "a", count: 40)
        appState.recordAssist(
            result: .pullOnly(.updated(branch: repo.branch, commitSHA: newSHA)),
            health: RepoAssistHealth(
                kind: .updated,
                lastAttemptDate: Date(),
                lastSuccessDate: Date(),
                commitSHA: newSHA
            ),
            repoID: repo.id
        )
        await waitUntil { fixture.repository.repoInfoCallCount == 1 }
        XCTAssertEqual(fixture.repository.repoInfoCallCount, 1, "A pass that transferred data must rescan the working tree")
    }

    @MainActor
    func testAppStateRecordAssistOnlyAdvancesLastSyncDateWhenDataTransferred() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let persistenceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("record-assist-sync-date-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: persistenceURL) }
        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            reposFileURL: persistenceURL,
            loadPersistedState: false
        )
        var repo = fixture.repoConfig
        repo.assist.enabled = true
        let staleSyncDate = Date(timeIntervalSinceNow: -3600)
        repo.gitState.lastSyncDate = staleSyncDate
        appState.repos = [repo]

        // An up-to-date verification on app open must not reset the repo-card
        // "last sync" clock — otherwise the chip always reads "just now".
        appState.recordAssist(
            result: .pullOnly(.upToDate(branch: repo.branch, commitSHA: repo.gitState.commitSHA)),
            health: RepoAssistHealth(
                kind: .upToDate,
                lastAttemptDate: Date(),
                lastSuccessDate: Date(),
                commitSHA: repo.gitState.commitSHA
            ),
            repoID: repo.id
        )
        let unchanged = try XCTUnwrap(appState.repo(id: repo.id)?.gitState.lastSyncDate)
        XCTAssertEqual(
            unchanged.timeIntervalSince(staleSyncDate),
            0,
            accuracy: 0.001,
            "An up-to-date verification must not advance lastSyncDate"
        )

        // A pass that pulled commits moved data and must advance the clock.
        let newSHA = String(repeating: "b", count: 40)
        appState.recordAssist(
            result: .pullOnly(.updated(branch: repo.branch, commitSHA: newSHA)),
            health: RepoAssistHealth(
                kind: .updated,
                lastAttemptDate: Date(),
                lastSuccessDate: Date(),
                commitSHA: newSHA
            ),
            repoID: repo.id
        )
        let advanced = try XCTUnwrap(appState.repo(id: repo.id)?.gitState.lastSyncDate)
        XCTAssertGreaterThan(
            advanced.timeIntervalSince(staleSyncDate), 3500,
            "A pass that transferred data must advance lastSyncDate"
        )
    }

    @MainActor
    func testPushSyncRegistrationBodyOnlyIncludesClonedGitHubRepos() {
        var cloned = RepoConfig(repoURL: "https://github.com/CodyBontecou/Travel.git", branch: "main", authorName: "A", authorEmail: "a@b.c", vaultFolderName: "travel")
        cloned.gitState.commitSHA = "abc123"
        var notCloned = RepoConfig(repoURL: "https://github.com/CodyBontecou/Other.git", branch: "main", authorName: "A", authorEmail: "a@b.c", vaultFolderName: "other")
        notCloned.gitState.commitSHA = ""
        var nonGitHub = RepoConfig(repoURL: "https://gitlab.com/someone/repo.git", branch: "main", authorName: "A", authorEmail: "a@b.c", vaultFolderName: "repo")
        nonGitHub.gitState.commitSHA = "abc123"

        let body = PushSyncManager.makeRegistrationBody(
            tokenHex: String(repeating: "a", count: 64),
            repos: [cloned, notCloned, nonGitHub],
            deviceSecret: "test-secret-123"
        )
        let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNotNil(json)
        XCTAssertEqual(json?["token"] as? String, String(repeating: "a", count: 64))
        XCTAssertEqual(json?["deviceSecret"] as? String, "test-secret-123")
        let names = json?["repos"] as? [String] ?? []
        XCTAssertEqual(names.count, 1)
        XCTAssertTrue(names.first?.lowercased().hasSuffix("/travel") == true, "expected owner/travel, got \(names)")
    }

    @MainActor
    func testPushSyncRegistrationFingerprintIsStableAcrossInventoryOrder() {
        var alpha = RepoConfig(repoURL: "https://github.com/Acme/Alpha.git", branch: "main", authorName: "A", authorEmail: "a@b.c", vaultFolderName: "alpha")
        alpha.gitState.commitSHA = "abc123"
        var beta = RepoConfig(repoURL: "https://github.com/Acme/Beta.git", branch: "main", authorName: "A", authorEmail: "a@b.c", vaultFolderName: "beta")
        beta.gitState.commitSHA = "def456"
        let first = PushSyncManager.makeRegistrationBody(
            tokenHex: String(repeating: "a", count: 64),
            repos: [alpha, beta],
            deviceSecret: "test-secret-123"
        )
        let reordered = PushSyncManager.makeRegistrationBody(
            tokenHex: String(repeating: "a", count: 64),
            repos: [beta, alpha, alpha],
            deviceSecret: "test-secret-123"
        )
        let changedToken = PushSyncManager.makeRegistrationBody(
            tokenHex: String(repeating: "b", count: 64),
            repos: [alpha, beta],
            deviceSecret: "test-secret-123"
        )

        XCTAssertEqual(first, reordered)
        XCTAssertEqual(
            PushSyncManager.registrationFingerprint(for: first),
            PushSyncManager.registrationFingerprint(for: reordered)
        )
        XCTAssertNotEqual(
            PushSyncManager.registrationFingerprint(for: first),
            PushSyncManager.registrationFingerprint(for: changedToken)
        )
    }

    func testPushSyncSetupIsOfferedOnlyWhenItWouldHelp() {
        func repo(_ url: String, cloned: Bool = true, excluded: Bool = false) -> RepoConfig {
            var repo = RepoConfig(repoURL: url, branch: "main", authorName: "", authorEmail: "", vaultFolderName: "v")
            if cloned { repo.gitState.commitSHA = String(repeating: "a", count: 40) }
            repo.assist.excludedFromAutomaticSync = excluded
            return repo
        }
        func offer(_ repos: [RepoConfig], pull: Bool = true, connected: Bool = false) -> Bool {
            PushSyncManager.shouldOfferSetup(automaticPull: pull, hasGitHubConnection: connected, repos: repos)
        }
        let github = repo("https://github.com/example/notes")
        let gitlab = repo("https://gitlab.com/example/notes")

        XCTAssertTrue(github.isCloned)
        XCTAssertTrue(offer([gitlab, github]))
        XCTAssertTrue(offer([repo("git@github.com:example/notes.git")]))
        XCTAssertFalse(offer([]))
        XCTAssertFalse(offer([gitlab]), "Push Sync is GitHub only")
        XCTAssertFalse(offer([github], pull: false), "A push wake only runs automatic pulls")
        XCTAssertFalse(offer([github], connected: true))
        XCTAssertFalse(offer([repo("https://github.com/example/notes", cloned: false)]))
        XCTAssertFalse(offer([repo("https://github.com/example/notes", excluded: true)]))
    }

    @MainActor
    func testPushSyncHexStringFormatting() {
        let data = Data([0x00, 0x0f, 0xff, 0xa5])
        XCTAssertEqual(PushSyncManager.hexString(from: data), "000fffa5")
        XCTAssertEqual(PushSyncManager.hexString(from: Data()).count, 0)
    }

    @MainActor
    func testPushSyncDefaultWorkerURLMatchesProductionRelay() {
        XCTAssertEqual(
            PushSyncManager.defaultWorkerURL.absoluteString,
            "https://syncmd-push.costream.workers.dev"
        )
    }

    func testPushSyncEventParserAcceptsCombinedAlertWakeAndRejectsUnsafeRouting() throws {
        let payload: [AnyHashable: Any] = [
            "aps": [
                "alert": ["title": "owner/vault", "body": "Update available"],
                "content-available": 1,
                "interruption-level": "passive",
            ],
            "repo": "Owner/Vault",
            "branch": "feature/mobile-notes",
            "head": String(repeating: "A", count: 40),
            "hint": "delivery-1234",
        ]
        let event = try XCTUnwrap(PushSyncEvent.parse(payload))
        XCTAssertEqual(event.repositoryFullName, "owner/vault")
        XCTAssertEqual(event.branch, "feature/mobile-notes")
        XCTAssertEqual(event.headSHA, String(repeating: "a", count: 40))
        XCTAssertEqual(event.hintID, "delivery-1234")

        for invalid: [AnyHashable: Any] in [
            ["aps": ["alert": "missing wake"], "repo": "owner/vault", "branch": "main", "hint": "event-1234"],
            ["aps": ["content-available": 0], "repo": "owner/vault", "branch": "main", "hint": "event-1234"],
            ["aps": ["content-available": 1], "repo": "../vault", "branch": "main", "hint": "event-1234"],
            ["aps": ["content-available": 1], "repo": "owner/private/vault", "branch": "main", "hint": "event-1234"],
            ["aps": ["content-available": 1], "repo": "owner/vault", "branch": "", "hint": "event-1234"],
            ["aps": ["content-available": 1], "repo": "owner/vault", "branch": "main", "hint": "bad hint/value"],
            ["aps": ["content-available": 1], "repo": "owner/vault", "branch": "main", "head": "not-a-sha", "hint": "event-1234"],
            ["aps": ["content-available": 1], "repo": "owner/vault", "branch": "main", "head": String(repeating: "a", count: 41), "hint": "event-1234"],
            ["aps": ["content-available": 1], "repo": "owner/vault", "branch": "main", "head": String(repeating: "Ａ", count: 40), "hint": "event-1234"],
        ] {
            XCTAssertNil(PushSyncEvent.parse(invalid))
        }
    }

    @MainActor
    func testPushSyncNotificationBridgeCompletesNewDataOnceBeforeTimeout() async throws {
        let bridge = PushSyncNotificationBridge()
        let completed = expectation(description: "remote notification completed")
        completed.assertForOverFulfill = true
        var results: [UIBackgroundFetchResult] = []
        var cancellationCount = 0
        bridge.connectForTesting(
            timeoutNanoseconds: 50_000_000,
            process: { _ in
                .completed(.pullOnly(.updated(
                    branch: "main",
                    commitSHA: String(repeating: "a", count: 40)
                )))
            },
            cancel: { _ in cancellationCount += 1 }
        )

        bridge.didReceive(userInfo: pushSyncWakePayload()) { result in
            results.append(result)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 2)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(results, [.newData])
        XCTAssertEqual(cancellationCount, 0)
        XCTAssertEqual(
            DebugLogger.shared.entries.last?.message,
            "APNs background reconciliation transferred data"
        )
    }

    @MainActor
    func testPushSyncNotificationBridgeTimesOutCancelsAndCompletesExactlyOnce() async {
        let bridge = PushSyncNotificationBridge()
        let operationGate = AsyncGate()
        let cancelled = expectation(description: "targeted push work cancelled")
        let completed = expectation(description: "remote notification completed once")
        completed.assertForOverFulfill = true
        var results: [UIBackgroundFetchResult] = []
        bridge.connectForTesting(
            timeoutNanoseconds: 1_000_000,
            process: { _ in
                await operationGate.wait()
                return .completed(.pullOnly(.updated(
                    branch: "main",
                    commitSHA: String(repeating: "a", count: 40)
                )))
            },
            cancel: { _ in cancelled.fulfill() }
        )

        bridge.didReceive(userInfo: pushSyncWakePayload()) { result in
            results.append(result)
            completed.fulfill()
        }
        await fulfillment(of: [cancelled, completed], timeout: 2)
        await operationGate.open()
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(results, [.failed])
        XCTAssertEqual(
            DebugLogger.shared.entries.last?.message,
            "APNs background reconciliation timed out"
        )
    }

    @MainActor
    func testRemotePushReconcilesOnlyMatchingEnabledBranchWithPullConsent() async {
        var repo = RepoConfig(
            repoURL: "https://github.com/Owner/Vault.git",
            branch: "main",
            authorName: "One",
            authorEmail: "one@example.com",
            vaultFolderName: "vault"
        )
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let harness = await PremiumRuntimeTestHarness.make(
            repo: repo,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)

        let matching = PushSyncEvent(
            repositoryFullName: "owner/vault",
            branch: "main",
            headSHA: String(repeating: "a", count: 40),
            hintID: "event-match"
        )
        let result = await harness.runtime.processPush(matching)
        XCTAssertNotEqual(result, .ignored)
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 1)

        let wrongBranch = PushSyncEvent(
            repositoryFullName: "owner/vault",
            branch: "feature",
            headSHA: String(repeating: "b", count: 40),
            hintID: "event-wrong-branch"
        )
        let wrongBranchResult = await harness.runtime.processPush(wrongBranch)
        XCTAssertEqual(wrongBranchResult, .ignored)
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 1)
    }

    @MainActor
    func testRemotePushDoesNoGitWhenAutomaticPullConsentIsOff() async {
        var repo = RepoConfig(
            repoURL: "https://github.com/owner/vault.git",
            branch: "main",
            authorName: "One",
            authorEmail: "one@example.com",
            vaultFolderName: "vault"
        )
        repo.gitState.commitSHA = String(repeating: "1", count: 40)
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let harness = await PremiumRuntimeTestHarness.make(
            repo: repo,
            backgroundScheduler: NoopPremiumBackgroundProcessingScheduler()
        )
        defer { harness.cleanup() }
        await harness.runtime.setAutomaticallySyncAllRepositories(true)
        harness.runtime.setAutomaticallyPullRemoteChanges(false)
        harness.runtime.setAutomaticallyPushLocalChanges(true)

        let result = await harness.runtime.processPush(PushSyncEvent(
            repositoryFullName: "owner/vault",
            branch: "main",
            headSHA: String(repeating: "a", count: 40),
            hintID: "event-pull-disabled"
        ))

        XCTAssertEqual(result, .ignored)
        XCTAssertEqual(harness.repository.executePullOnlyCallCount, 0)
        XCTAssertEqual(harness.repository.pullPlanCallCount, 0)
        XCTAssertTrue(harness.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testBackgroundCoordinatorClassifiesPostUpdateLFSAuthenticationAsAuthenticationAttention() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let newCommit = String(repeating: "e", count: 40)
        fixture.repository.pullPlanResult = PullPlan(
            action: .fastForward, branch: "main", localCommitSHA: repo.gitState.commitSHA,
            remoteCommitSHA: newCommit, hasLocalChanges: false, aheadBy: 0, behindBy: 1
        )
        fixture.repository.pullResult = .success(LocalPullResult(
            updated: true, newCommitSHA: newCommit,
            attention: .lfsAuthenticationOrTrustRequired(message: "Trust required")
        ))
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )

        let result = await coordinator.reconcile(repoID: repo.id)

        XCTAssertTrue(result.didTransferData)
        XCTAssertEqual(provider.repo.gitState.commitSHA, newCommit)
        XCTAssertEqual(provider.repo.assist.health.kind, .attention)
        XCTAssertEqual(provider.repo.assist.health.attention, .authenticationOrTrust)
    }

    func testLocalGitPullOnlySafeCheckoutPreservesWriteArrivingAfterFinalStatusRead() async throws {
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-PullOnlyCheckoutRace")
        defer { try? FileManager.default.removeItem(at: repoURL) }
        let originURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-PullOnlyCheckoutRace-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("README.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        _ = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let baseSHA = try await setup.repoInfo().commitSHA
        try "remote\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        let remoteSHA = try await setup.commitLocal(message: "Remote", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        let service = LocalGitService(localURL: repoURL, pullOnlyBeforeCheckout: {
            try? "external write\n".write(to: fileURL, atomically: true, encoding: .utf8)
        })

        let execution = try await service.executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(execution.plan.action, .blockedByLocalChanges)
        XCTAssertNil(execution.pullResult)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "external write\n")
        let finalInfo = try await service.repoInfo()
        XCTAssertEqual(finalInfo.commitSHA, baseSHA)
    }

    func testLocalGitPullOnlyNormalizesCleanHydratedLFSForSafeUpdateAndDeletion() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-LFSSafeCheckout")
        defer { try? fm.removeItem(at: repoURL) }
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSSafeCheckout-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: originURL) }
        let changedURL = repoURL.appendingPathComponent("Changed.pdf")
        let deletedURL = repoURL.appendingPathComponent("Deleted.pdf")
        let oldChanged = Data("old hydrated changed bytes\n".utf8)
        let oldDeleted = Data("old hydrated deleted bytes\n".utf8)
        let newChanged = Data("new hydrated changed bytes\n".utf8)
        try "*.pdf filter=lfs diff=lfs merge=lfs -text\n".write(
            to: repoURL.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8
        )
        try oldChanged.write(to: changedURL)
        try oldDeleted.write(to: deletedURL)
        let setup = LocalGitService(localURL: repoURL)
        try await setup.stageAll()
        let baseSHA = try await setup.commitLocal(message: "Base LFS", authorName: "Tests", authorEmail: "tests@example.com")

        try newChanged.write(to: changedURL)
        try fm.removeItem(at: deletedURL)
        try await setup.stageAll()
        let remoteSHA = try await setup.commitLocal(message: "Remote LFS update", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try oldChanged.write(to: changedURL)
        try oldDeleted.write(to: deletedURL)
        let cleanBeforePull = try await setup.repoInfo()
        XCTAssertEqual(cleanBeforePull.changeCount, 0)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")

        let execution = try await setup.executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(execution.plan.action, .fastForward)
        XCTAssertEqual(execution.pullResult?.newCommitSHA, remoteSHA)
        XCTAssertNil(execution.pullResult?.attention)
        XCTAssertEqual(try Data(contentsOf: changedURL), newChanged)
        XCTAssertFalse(fm.fileExists(atPath: deletedURL.path))
        let finalInfo = try await setup.repoInfo()
        XCTAssertEqual(finalInfo.commitSHA, remoteSHA)
        XCTAssertEqual(finalInfo.changeCount, 0)
    }

    func testLocalGitPullOnlyRollsBackNormalizedHydrationWhenAnotherPathConflicts() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-LFSNormalizationRollback")
        defer { try? fm.removeItem(at: repoURL) }
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSNormalizationRollback-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: originURL) }
        let lfsURL = repoURL.appendingPathComponent("A.pdf")
        let conflictURL = repoURL.appendingPathComponent("Z.md")
        let oldData = Data("old hydrated data\n".utf8)
        let newData = Data("new hydrated data\n".utf8)
        try "*.pdf filter=lfs diff=lfs merge=lfs -text\n".write(
            to: repoURL.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8
        )
        try oldData.write(to: lfsURL)
        try "base\n".write(to: conflictURL, atomically: true, encoding: .utf8)
        let setup = LocalGitService(localURL: repoURL)
        try await setup.stageAll()
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try newData.write(to: lfsURL)
        try "remote\n".write(to: conflictURL, atomically: true, encoding: .utf8)
        try await setup.stageAll()
        let remoteSHA = try await setup.commitLocal(message: "Remote", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try oldData.write(to: lfsURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        let service = LocalGitService(localURL: repoURL, pullOnlyBeforeCheckout: {
            try? "external\n".write(to: conflictURL, atomically: true, encoding: .utf8)
        })

        let execution = try await service.executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(execution.plan.action, .blockedByLocalChanges)
        XCTAssertNil(execution.pullResult)
        XCTAssertEqual(try Data(contentsOf: lfsURL), oldData)
        XCTAssertEqual(try String(contentsOf: conflictURL, encoding: .utf8), "external\n")
        let finalInfo = try await setup.repoInfo()
        XCTAssertEqual(finalInfo.commitSHA, baseSHA)
    }

    func testLocalGitPullOnlyAdvancesHEADAndReturnsAttentionWhenPostCommitHydrationConflicts() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-LFSPostCommitAttention")
        defer { try? fm.removeItem(at: repoURL) }
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSPostCommitAttention-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Manual.pdf")
        let oldData = Data("old hydrated data\n".utf8)
        let newData = Data("new hydrated data\n".utf8)
        let externalData = Data("edit during hydration\n".utf8)
        try "*.pdf filter=lfs diff=lfs merge=lfs -text\n".write(
            to: repoURL.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8
        )
        try oldData.write(to: fileURL)
        let setup = LocalGitService(localURL: repoURL)
        try await setup.stageAll()
        let baseSHA = try await setup.commitLocal(message: "Base LFS", authorName: "Tests", authorEmail: "tests@example.com")
        try newData.write(to: fileURL)
        try await setup.stageAll()
        let remoteSHA = try await setup.commitLocal(message: "Remote LFS", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try oldData.write(to: fileURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        let service = LocalGitService(localURL: repoURL, pullOnlyBeforeLFSReplacement: { path in
            if path == "Manual.pdf" { try? externalData.write(to: fileURL, options: .atomic) }
        })

        let execution = try await service.executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(execution.plan.action, .fastForward)
        XCTAssertEqual(execution.pullResult?.updated, true)
        XCTAssertEqual(execution.pullResult?.newCommitSHA, remoteSHA)
        XCTAssertEqual(
            execution.pullResult?.attention,
            .lfsHydrationBlockedByLocalChanges(path: "Manual.pdf")
        )
        let finalInfo = try await setup.repoInfo()
        XCTAssertEqual(finalInfo.commitSHA, remoteSHA)
        XCTAssertEqual(try Data(contentsOf: fileURL), externalData)
    }

    func testLocalGitPullOnlyPreservesEditArrivingBeforeLFSNormalization() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-LFSNormalizationRace")
        defer { try? fm.removeItem(at: repoURL) }
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSNormalizationRace-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Manual.pdf")
        let oldData = Data("old hydrated data\n".utf8)
        let newData = Data("new hydrated data\n".utf8)
        let externalData = Data("external edit data\n".utf8)
        try "*.pdf filter=lfs diff=lfs merge=lfs -text\n".write(
            to: repoURL.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8
        )
        try oldData.write(to: fileURL)
        let setup = LocalGitService(localURL: repoURL)
        try await setup.stageAll()
        let baseSHA = try await setup.commitLocal(message: "Base LFS", authorName: "Tests", authorEmail: "tests@example.com")
        try newData.write(to: fileURL)
        try await setup.stageAll()
        let remoteSHA = try await setup.commitLocal(message: "Remote LFS", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try oldData.write(to: fileURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        let service = LocalGitService(localURL: repoURL, pullOnlyBeforeCheckout: {
            try? externalData.write(to: fileURL, options: .atomic)
        })

        let execution = try await service.executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(execution.plan.action, .blockedByLocalChanges)
        XCTAssertNil(execution.pullResult)
        XCTAssertEqual(try Data(contentsOf: fileURL), externalData)
        let finalInfo = try await setup.repoInfo()
        XCTAssertEqual(finalInfo.commitSHA, baseSHA)
    }

    func testLocalGitPullOnlyDoesNotOverwriteBranchAdvancedAfterAncestryValidation() async throws {
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-PullOnlyRefRace")
        defer { try? FileManager.default.removeItem(at: repoURL) }
        let originURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-PullOnlyRefRace-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("README.md")
        let setup = LocalGitService(localURL: repoURL)

        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        _ = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let baseSHA = try await setup.repoInfo().commitSHA

        try "remote\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        let remoteSHA = try await setup.commitLocal(message: "Remote", authorName: "Tests", authorEmail: "tests@example.com")

        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try "concurrent\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        let concurrentSHA = try await setup.commitLocal(message: "Concurrent", authorName: "Tests", authorEmail: "tests@example.com")

        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        let service = LocalGitService(localURL: repoURL, pullOnlyBeforeCheckout: {
            try? setLocalBranchRef(repoURL: repoURL, branch: "main", sha: concurrentSHA)
        })

        do {
            _ = try await service.executePullOnly(pat: "", expectedBranch: "main")
            XCTFail("Expected a concurrent branch update to abort the fast-forward")
        } catch LocalGitError.pullDiverged {
            // The external commit remains authoritative; automation fails closed.
        }

        let finalInfo = try await service.repoInfo()
        XCTAssertEqual(finalInfo.commitSHA, concurrentSHA)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "base\n")
        XCTAssertNotEqual(finalInfo.commitSHA, remoteSHA)

        // The same transaction path still performs an ordinary clean
        // fast-forward once the fixture is restored to the expected base.
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        let successful = try await LocalGitService(localURL: repoURL).executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertEqual(successful.plan.action, .fastForward)
        XCTAssertEqual(successful.pullResult?.updated, true)
        XCTAssertEqual(successful.pullResult?.newCommitSHA, remoteSHA)
        let successfulInfo = try await setup.repoInfo()
        XCTAssertEqual(successfulInfo.commitSHA, remoteSHA)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "remote\n")
    }

    func testLocalGitPullOnlyHoldsIndexLockAcrossCheckoutAndRefCommit() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-PullOnlyIndexLock")
        defer { try? fm.removeItem(at: repoURL) }
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-PullOnlyIndexLock-Origin-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("README.md")
        let setup = LocalGitService(localURL: repoURL)

        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        _ = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let baseBranch = try await setup.repoInfo().branch
        try await setup.createBranch(name: "feature")
        try await setup.switchBranch(name: "feature")
        try "feature\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        _ = try await setup.commitLocal(message: "Feature", authorName: "Tests", authorEmail: "tests@example.com")
        try await setup.switchBranch(name: baseBranch)
        try "local\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        let localSHA = try await setup.commitLocal(message: "Local", authorName: "Tests", authorEmail: "tests@example.com")
        try "remote\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        let remoteSHA = try await setup.commitLocal(message: "Remote", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: localSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")

        let lockHeld = expectation(description: "pull-only holds index lock")
        let releaseLock = DispatchSemaphore(value: 0)
        let service = LocalGitService(localURL: repoURL, pullOnlyAfterIndexLock: {
            lockHeld.fulfill()
            releaseLock.wait()
        })
        let pullTask = Task { try await service.executePullOnly(pat: "", expectedBranch: "main") }
        await fulfillment(of: [lockHeld], timeout: 5)
        let indexLockURL = repoURL.appendingPathComponent(".git/index.lock")
        XCTAssertTrue(fm.fileExists(atPath: indexLockURL.path))

        do {
            _ = try await setup.mergeBranch(
                name: "feature",
                authorName: "Tests",
                authorEmail: "tests@example.com"
            )
            XCTFail("A concurrent merge must not mutate the index while pull-only owns index.lock")
        } catch LocalGitError.mergeConflictsDetected {
            XCTFail("The concurrent conflict must be rejected before its index is persisted")
        } catch {}
        let conflictWhileLocked = try await setup.conflictSession()
        let infoWhileLocked = try await setup.repoInfo()
        XCTAssertFalse(conflictWhileLocked.isActive)
        XCTAssertEqual(infoWhileLocked.commitSHA, localSHA)
        XCTAssertTrue(fm.fileExists(atPath: indexLockURL.path))

        releaseLock.signal()
        let execution = try await pullTask.value
        XCTAssertEqual(execution.plan.action, .fastForward)
        XCTAssertEqual(execution.pullResult?.newCommitSHA, remoteSHA)
        let finalInfo = try await setup.repoInfo()
        XCTAssertEqual(finalInfo.commitSHA, remoteSHA)
        XCTAssertFalse(fm.fileExists(atPath: indexLockURL.path))
    }

    /// Issue #111: a detached HEAD made pull look up the symbolic
    /// refs/remotes/origin/HEAD and force-unwrap its missing direct target,
    /// crashing the app on every manual and automatic pull.
    func testLocalGitPullOnDetachedHeadThrowsInsteadOfCrashing() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-DetachedHeadPull")
        defer { try? fm.removeItem(at: repoURL) }
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-DetachedHeadPull-Origin-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? fm.removeItem(at: originURL) }
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "remote\n".write(to: repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        let remoteSHA = try await setup.commitLocal(message: "Remote", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: baseSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")

        // What `git clone` leaves behind, plus a detached HEAD (for example
        // after an interrupted rebase or a commit checked out elsewhere).
        do {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            XCTAssertEqual(git_repository_open(&repo, repoURL.path), 0)
            var symbolic: OpaquePointer?
            defer { if let symbolic { git_reference_free(symbolic) } }
            XCTAssertEqual(git_reference_symbolic_create(
                &symbolic, repo, "refs/remotes/origin/HEAD", "refs/remotes/origin/main", 1, "test clone"
            ), 0)
            var baseOID = git_oid()
            XCTAssertEqual(baseSHA.withCString { git_oid_fromstr(&baseOID, $0) }, 0)
            XCTAssertEqual(git_repository_set_head_detached(repo, &baseOID), 0)
        }

        let service = LocalGitService(localURL: repoURL)
        do {
            _ = try await service.pullPlan(pat: "")
            XCTFail("Pull planning on a detached HEAD must throw")
        } catch LocalGitError.detachedHead {
        }
        do {
            _ = try await service.executePullOnly(pat: "", expectedBranch: "main")
            XCTFail("Pull on a detached HEAD must throw")
        } catch LocalGitError.detachedHead {
        }

        let result = await RepositoryPullRunner().run(repository: service, credentials: "", expectedBranch: "main")
        XCTAssertEqual(result, .failed(message: LocalGitError.detachedHead.localizedDescription))
        let info = try await service.repoInfo()
        XCTAssertEqual(info.commitSHA, baseSHA, "A refused pull leaves the checkout untouched")
    }

    func testLocalGitPullOnlyCancellationBeforeMutationPreventsCheckoutAndReleasesLease() async throws {
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-PullOnlyCancellation")
        defer { try? FileManager.default.removeItem(at: repoURL) }
        let originURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-PullOnlyCancellation-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("README.md")
        let setup = LocalGitService(localURL: repoURL)

        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        _ = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let baseSHA = try await setup.repoInfo().commitSHA
        try "remote\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        let remoteSHA = try await setup.commitLocal(message: "Remote", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")

        let beforeMutation = expectation(description: "real LocalGitService reached final pre-mutation hook")
        let releaseHook = DispatchSemaphore(value: 0)
        let service = LocalGitService(localURL: repoURL, pullOnlyBeforeCheckout: {
            beforeMutation.fulfill()
            releaseHook.wait()
        })
        let coordinator = RepositoryOperationCoordinator()
        let serialized = SerializedGitRepository(base: service, localURL: repoURL, coordinator: coordinator)
        let pull = Task {
            await RepositoryPullRunner().run(repository: serialized, credentials: "", expectedBranch: "main")
        }

        await fulfillment(of: [beforeMutation], timeout: 2)
        pull.cancel()
        releaseHook.signal()
        let cancelledResult = await pull.value
        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertNil(cancelledResult.newCommitSHA)

        let infoAfterCancellation = try await setup.repoInfo()
        XCTAssertEqual(infoAfterCancellation.commitSHA, baseSHA)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "base\n")

        // Acquiring through the same coordinator proves the canceled operation
        // returned from detached work and released its repository lease.
        let postCancellationInfo = try await serialized.repoInfo()
        XCTAssertEqual(postCancellationInfo.commitSHA, baseSHA)
        XCTAssertEqual(postCancellationInfo.changeCount, 0)
        let retryRepository = SerializedGitRepository(base: setup, localURL: repoURL, coordinator: coordinator)
        let retry = await RepositoryPullRunner().run(repository: retryRepository, credentials: "", expectedBranch: "main")
        XCTAssertEqual(retry, .updated(branch: "main", commitSHA: remoteSHA))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "remote\n")
    }

    func testPullPlanClassifierDistinguishesFastForwardBlockedAndDiverged() {
        XCTAssertEqual(
            LocalGitService.classifyPullAction(ahead: 0, behind: 3, hasLocalChanges: false),
            .fastForward
        )
        XCTAssertEqual(
            LocalGitService.classifyPullAction(ahead: 0, behind: 1, hasLocalChanges: true),
            .blockedByLocalChanges
        )
        XCTAssertEqual(
            LocalGitService.classifyPullAction(ahead: 2, behind: 2, hasLocalChanges: false),
            .diverged
        )
        XCTAssertEqual(
            LocalGitService.classifyPullAction(ahead: 4, behind: 0, hasLocalChanges: false),
            .upToDate
        )
    }

    func testGitRemoteURLParsesGitHubSelfHostedAndSSHRemotes() {
        let gitHubShortcut = GitRemoteURL.parse("owner/repo")
        XCTAssertEqual(gitHubShortcut?.cloneURLString, "https://github.com/owner/repo.git")
        XCTAssertEqual(gitHubShortcut?.repoName, "repo")
        XCTAssertEqual(gitHubShortcut?.ownerName, "owner")
        XCTAssertEqual(gitHubShortcut?.isGitHub, true)

        let selfHosted = GitRemoteURL.parse("https://git.example.com/team/notes.git")
        XCTAssertEqual(selfHosted?.repoName, "notes")
        XCTAssertEqual(selfHosted?.ownerName, "team")
        XCTAssertEqual(selfHosted?.isGitHub, false)
        XCTAssertEqual(selfHosted?.cloneURLString, "https://git.example.com/team/notes.git")

        let ssh = GitRemoteURL.parse("git@git.example.com:team/notes.git")
        XCTAssertEqual(ssh?.repoName, "notes")
        XCTAssertEqual(ssh?.ownerName, "team")
        XCTAssertEqual(ssh?.username, "git")
        XCTAssertEqual(ssh?.isSSH, true)
    }

    func testGitRemoteCredentialsTransportPayloadRoundTripsAndSupportsLegacyPAT() {
        let credentials = GitRemoteCredentials.sshKey(
            username: "git",
            privateKey: "-----BEGIN OPENSSH PRIVATE KEY-----\nkey\n-----END OPENSSH PRIVATE KEY-----",
            publicKey: "ssh-ed25519 AAAA test",
            passphrase: "secret"
        )

        let decoded = GitRemoteCredentials.fromTransportPayload(credentials.transportPayload)
        XCTAssertEqual(decoded, credentials)

        let legacy = GitRemoteCredentials.fromTransportPayload("ghp_legacy")
        XCTAssertEqual(legacy.method, .gitHubPAT)
        XCTAssertEqual(legacy.username, "x-access-token")
        XCTAssertEqual(legacy.password, "ghp_legacy")
    }

    @MainActor
    func testAppStatePullBlockedByLocalChangesDoesNotMutateRepoState() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }

        fixture.repository.pullPlanResult = PullPlan(
            action: .blockedByLocalChanges,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: "9999999999999999999999999999999999999999",
            hasLocalChanges: true,
            aheadBy: 0,
            behindBy: 1
        )

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        let completed = await appState.pull(repoID: fixture.repoConfig.id)

        XCTAssertTrue(completed, "Foreground pull preserves the legacy completed-classification contract")
        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, fixture.repoConfig.gitState.commitSHA)
        XCTAssertEqual(appState.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .blockedByLocalChanges)
    }

    @MainActor
    func testAppStateCancelledRefreshDuringFileRevertDoesNotShowError() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        let revertStarted = expectation(description: "File revert holds repository lease")
        fixture.repository.discardChangesGate = gate
        fixture.repository.discardChangesStarted = { revertStarted.fulfill() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let repoID = fixture.repoConfig.id
        let vaultURL = try XCTUnwrap(state.vaultURL(for: repoID))

        let revert = Task { await state.discardFileChanges(repoID: repoID, path: "Inbox.md") }
        await fulfillment(of: [revertStarted], timeout: 2)
        let refresh = Task { await state.pull(repoID: repoID, showsProgressDelay: false) }
        let deadline = Date().addingTimeInterval(2)
        while await RepositoryOperationCoordinator.shared.queuedOperationCount(at: vaultURL) == 0,
              Date() < deadline {
            await Task.yield()
        }
        let queuedCount = await RepositoryOperationCoordinator.shared.queuedOperationCount(at: vaultURL)
        XCTAssertGreaterThan(queuedCount, 0, "Refresh must wait behind the in-progress revert")

        refresh.cancel()
        let completed = await refresh.value
        await gate.open()
        await revert.value

        XCTAssertFalse(completed, "A cancelled refresh is not a completed pull")
        XCTAssertEqual(fixture.repository.discardedPaths, ["Inbox.md"])
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 0, "Cancelled refresh must not start Git work")
        XCTAssertFalse(state.showError, "Cancellation must not open the Error alert: \(state.lastError ?? "nil")")
        XCTAssertNil(state.lastError)
        XCTAssertNil(state.pullOutcomeByRepo[repoID], "Cancellation must not leave a failed pull banner")
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)

        let retryCompleted = await state.pull(repoID: repoID, showsProgressDelay: false)
        XCTAssertTrue(retryCompleted, "The repository lease must remain usable after cancellation")
        XCTAssertEqual(state.pullOutcomeByRepo[repoID]?.kind, .upToDate)
    }

    @MainActor
    func testAppStatePullCancelledBeforeStartingPreservesExistingOutcome() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let repoID = fixture.repoConfig.id
        let previous = PullOutcomeState(kind: .upToDate, message: "Previous pull completed", date: Date())
        state.pullOutcomeByRepo[repoID] = previous

        let refresh = Task { await state.pullOnly(repoID: repoID, showsProgressDelay: false) }
        refresh.cancel()
        let result = await refresh.value

        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 0)
        XCTAssertEqual(state.pullOutcomeByRepo[repoID], previous)
        XCTAssertFalse(state.showError)
        XCTAssertNil(state.lastError)
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
    }

    @MainActor
    func testAppStatePullCancellationFromGitDoesNotShowErrorOrChangeCommit() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.executePullOnlyResult = .failure(CancellationError())
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let repoID = fixture.repoConfig.id

        let result = await state.pullOnly(repoID: repoID, showsProgressDelay: false)

        XCTAssertEqual(result, .cancelled)
        XCTAssertFalse(state.showError)
        XCTAssertNil(state.lastError)
        XCTAssertNil(state.pullOutcomeByRepo[repoID])
        XCTAssertEqual(state.repo(id: repoID)?.gitState, fixture.repoConfig.gitState)
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
    }

    @MainActor
    func testAppStatePullStillShowsGenuineFetchFailures() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let error = URLError(.notConnectedToInternet)
        fixture.repository.executePullOnlyResult = .failure(error)
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let repoID = fixture.repoConfig.id

        let result = await state.pullOnly(repoID: repoID, showsProgressDelay: false)

        XCTAssertEqual(result, .failed(message: error.localizedDescription))
        XCTAssertTrue(state.showError)
        XCTAssertEqual(state.lastError, error.localizedDescription)
        XCTAssertEqual(state.pullOutcomeByRepo[repoID]?.kind, .failed)
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
    }

    @MainActor
    func testAppStatePullPreservesCompletedUpdateWhenRefreshIsCancelled() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        let started = expectation(description: "Pull started")
        let newSHA = "abababababababababababababababababababab"
        fixture.repository.executePullOnlyStarted = { started.fulfill() }
        fixture.repository.executePullOnlyGate = gate
        fixture.repository.pullPlanResult = PullPlan(
            action: .fastForward, branch: "main", localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: newSHA, hasLocalChanges: false, aheadBy: 0, behindBy: 1
        )
        fixture.repository.pullResult = .success(LocalPullResult(
            updated: true, newCommitSHA: newSHA, attention: .cancelledAfterUpdate
        ))
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        let repoID = fixture.repoConfig.id
        let refresh = Task { await state.pullOnly(repoID: repoID, showsProgressDelay: false) }
        await fulfillment(of: [started], timeout: 2)
        refresh.cancel()
        await gate.open()
        let result = await refresh.value

        XCTAssertEqual(result, .updatedWithAttention(branch: "main", commitSHA: newSHA, attention: .cancelledAfterUpdate))
        XCTAssertEqual(state.repo(id: repoID)?.gitState.commitSHA, newSHA)
        XCTAssertEqual(state.pullOutcomeByRepo[repoID]?.kind, .lfsHydrationBlocked)
        XCTAssertFalse(state.showError, "Completed-work attention must not display a raw cancellation error")
        XCTAssertFalse(state.isSyncing)
        XCTAssertNil(state.syncingRepoID)
    }

    @MainActor
    func testAppStatePullFastForwardUpdatesCommitAndOutcome() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let newCommit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        fixture.repository.pullPlanResult = PullPlan(
            action: .fastForward,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: newCommit,
            hasLocalChanges: false,
            aheadBy: 0,
            behindBy: 1
        )
        fixture.repository.pullResult = .success(LocalPullResult(updated: true, newCommitSHA: newCommit))

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.pull(repoID: fixture.repoConfig.id)
        await waitUntil { appState.changeCounts[fixture.repoConfig.id] != nil }

        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, newCommit)
        XCTAssertEqual(appState.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .fastForwarded)
    }

    @MainActor
    func testAppStatePushCurrentBranchPushesAheadCommitWithoutNewChanges() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main",
            commitSHA: fixture.repoConfig.gitState.commitSHA,
            changeCount: 0,
            syncState: .upToDate,
            statusEntries: []
        )

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]
        appState.syncStateByRepo[fixture.repoConfig.id] = .ahead

        let succeeded = await appState.pushCurrentBranch(repoID: fixture.repoConfig.id)

        XCTAssertTrue(succeeded)
        XCTAssertTrue(fixture.repository.didPushCurrentBranch)
        XCTAssertEqual(appState.syncStateByRepo[fixture.repoConfig.id], .upToDate)
    }

    func testSSHHostKeyTrustRequestFormatsUnknownAndChangedHostMessages() {
        let unknown = SSHHostKeyTrustRequest(
            repoID: UUID(),
            operation: .clone,
            trustError: .unknownHostKey(host: "forgejo.lan", port: 2222, algorithm: "ssh-ed25519", fingerprint: "SHA256:unknown", sawOtherKeyTypes: false)
        )
        XCTAssertEqual(unknown.title, "Trust SSH Host?")
        XCTAssertEqual(unknown.confirmButtonTitle, "Trust Host")
        XCTAssertEqual(unknown.host, "forgejo.lan")
        XCTAssertEqual(unknown.port, 2222)
        XCTAssertEqual(unknown.fingerprintToTrust, "SHA256:unknown")
        XCTAssertTrue(unknown.message.contains("forgejo.lan:2222"))
        XCTAssertTrue(unknown.message.contains("SHA256:unknown"))
        XCTAssertTrue(unknown.message.contains("Only trust it"))

        let changed = SSHHostKeyTrustRequest(
            repoID: UUID(),
            operation: .pull,
            trustError: .changedHostKey(
                host: "forgejo.lan",
                port: 22,
                algorithm: "ssh-rsa",
                expectedFingerprint: "SHA256:old",
                actualFingerprint: "SHA256:new"
            )
        )
        XCTAssertEqual(changed.title, "SSH Host Key Changed")
        XCTAssertEqual(changed.confirmButtonTitle, "Trust New Key")
        XCTAssertEqual(changed.host, "forgejo.lan")
        XCTAssertEqual(changed.port, 22)
        XCTAssertEqual(changed.fingerprintToTrust, "SHA256:new")
        XCTAssertTrue(changed.message.contains("Previously trusted"))
        XCTAssertTrue(changed.message.contains("SHA256:old"))
        XCTAssertTrue(changed.message.contains("SHA256:new"))
        XCTAssertTrue(changed.message.contains("Do not trust"))
    }

    @MainActor
    func testAppStateCloneUnknownSSHHostKeyPromptsInsteadOfShowingGenericError() async throws {
        let repoInfo = LocalRepoInfo(branch: "main", commitSHA: "1111111111111111111111111111111111111111", changeCount: 0)
        let repository = FakeGitRepository(repoInfoResult: repoInfo)
        let trustError = GitLFSSSHHostKeyTrustError.unknownHostKey(
            host: "forgejo.example.com",
            port: 22,
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:clone-unknown",
            sawOtherKeyTypes: false
        )
        repository.cloneResults = [.failure(LocalGitError.sshHostKeyTrustRequired(trustError))]
        let repo = RepoConfig(
            repoURL: "git@forgejo.example.com:team/notes.git",
            branch: "main",
            authorName: "Test User",
            authorEmail: "test@example.com",
            vaultFolderName: "SyncMD-SSHHostKey-\(UUID().uuidString)",
            authMethod: .sshKey,
            authUsername: "git"
        )
        let trustURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-Trust-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }
        let appState = AppState(
            gitRepositoryFactory: { _ in repository },
            sshHostKeyTrustStore: GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL),
            loadPersistedState: false
        )
        appState.repos = [repo]

        await appState.clone(repoID: repo.id)

        XCTAssertEqual(repository.cloneRemoteURLs, ["git@forgejo.example.com:team/notes.git"])
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.repoID, repo.id)
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.operation, .clone)
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.trustError, trustError)
        XCTAssertFalse(appState.showError)
        XCTAssertNil(appState.lastError)
    }

    @MainActor
    func testTrustingPendingSSHHostKeyPersistsFingerprintAndRetriesClone() async throws {
        let repoInfo = LocalRepoInfo(branch: "main", commitSHA: "2222222222222222222222222222222222222222", changeCount: 0)
        let repository = FakeGitRepository(repoInfoResult: repoInfo)
        let trustedFingerprint = "SHA256:clone-trusted-\(UUID().uuidString)"
        let trustError = GitLFSSSHHostKeyTrustError.unknownHostKey(
            host: "forgejo-retry.example.com",
            port: 2222,
            algorithm: "ssh-ed25519",
            fingerprint: trustedFingerprint,
            sawOtherKeyTypes: false
        )
        let clonedCommit = "3333333333333333333333333333333333333333"
        repository.cloneResults = [
            .failure(LocalGitError.sshHostKeyTrustRequired(trustError)),
            .success(LocalCloneResult(commitSHA: clonedCommit, branch: "main", fileCount: 7))
        ]
        let repo = RepoConfig(
            repoURL: "ssh://git@forgejo-retry.example.com:2222/team/notes.git",
            branch: "main",
            authorName: "Test User",
            authorEmail: "test@example.com",
            vaultFolderName: "SyncMD-SSHHostKey-Retry-\(UUID().uuidString)",
            authMethod: .sshKey,
            authUsername: "git"
        )
        let trustURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-Trust-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }
        let trustStore = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        let appState = AppState(
            gitRepositoryFactory: { _ in repository },
            sshHostKeyTrustStore: trustStore,
            loadPersistedState: false
        )
        appState.repos = [repo]

        await appState.clone(repoID: repo.id)
        XCTAssertNotNil(appState.pendingSSHHostKeyTrustRequest)

        await appState.trustPendingSSHHostKeyAndRetry()

        XCTAssertNil(appState.pendingSSHHostKeyTrustRequest)
        XCTAssertEqual(repository.cloneRemoteURLs.count, 2)
        XCTAssertEqual(trustStore.trustedFingerprints(forHost: "forgejo-retry.example.com", port: 2222).algorithms["ssh-ed25519"], trustedFingerprint)
        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, clonedCommit)
        XCTAssertFalse(appState.showError)
    }

    @MainActor
    func testCancelPendingSSHHostKeyTrustDoesNotPersistOrRetry() async throws {
        let repoInfo = LocalRepoInfo(branch: "main", commitSHA: "4444444444444444444444444444444444444444", changeCount: 0)
        let repository = FakeGitRepository(repoInfoResult: repoInfo)
        let trustError = GitLFSSSHHostKeyTrustError.unknownHostKey(
            host: "forgejo-cancel.example.com",
            port: 22,
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:cancelled",
            sawOtherKeyTypes: false
        )
        repository.cloneResults = [.failure(LocalGitError.sshHostKeyTrustRequired(trustError))]
        let repo = RepoConfig(
            repoURL: "git@forgejo-cancel.example.com:team/notes.git",
            branch: "main",
            authorName: "Test User",
            authorEmail: "test@example.com",
            vaultFolderName: "SyncMD-SSHHostKey-Cancel-\(UUID().uuidString)",
            authMethod: .sshKey,
            authUsername: "git"
        )
        let trustURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-Trust-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }
        let trustStore = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        let appState = AppState(
            gitRepositoryFactory: { _ in repository },
            sshHostKeyTrustStore: trustStore,
            loadPersistedState: false
        )
        appState.repos = [repo]

        await appState.clone(repoID: repo.id)
        appState.cancelPendingSSHHostKeyTrust()

        XCTAssertNil(appState.pendingSSHHostKeyTrustRequest)
        XCTAssertEqual(repository.cloneRemoteURLs.count, 1)
        XCTAssertNil(trustStore.trustedFingerprints(forHost: "forgejo-cancel.example.com", port: 22).algorithms["ssh-ed25519"])
        XCTAssertTrue(appState.showError)
        XCTAssertEqual(appState.lastError, "Clone cancelled: the SSH host key for forgejo-cancel.example.com:22 was not trusted.")
        XCTAssertTrue(DebugLogger.shared.entries.contains { $0.message == "SSH host key rejected by user" })
    }

    @MainActor
    func testAppStateCloneChangedSSHHostKeyBlocksAndWarns() async throws {
        let repoInfo = LocalRepoInfo(branch: "main", commitSHA: "7777777777777777777777777777777777777777", changeCount: 0)
        let repository = FakeGitRepository(repoInfoResult: repoInfo)
        let trustError = GitLFSSSHHostKeyTrustError.changedHostKey(
            host: "forgejo-changed.example.com",
            port: 22,
            algorithm: "ssh-ed25519",
            expectedFingerprint: "SHA256:old",
            actualFingerprint: "SHA256:new"
        )
        repository.cloneResults = [.failure(LocalGitError.sshHostKeyTrustRequired(trustError))]
        let repo = RepoConfig(
            repoURL: "git@forgejo-changed.example.com:team/notes.git",
            branch: "main",
            authorName: "Test User",
            authorEmail: "test@example.com",
            vaultFolderName: "SyncMD-SSHHostKey-Changed-\(UUID().uuidString)",
            authMethod: .sshKey,
            authUsername: "git"
        )
        let trustURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-Trust-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }
        let trustStore = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        try trustStore.trust(algorithm: "ssh-ed25519", fingerprint: "SHA256:old", host: "forgejo-changed.example.com", port: 22)
        let appState = AppState(
            gitRepositoryFactory: { _ in repository },
            sshHostKeyTrustStore: trustStore,
            loadPersistedState: false
        )
        appState.repos = [repo]

        await appState.clone(repoID: repo.id)

        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.title, "SSH Host Key Changed")
        XCTAssertTrue(appState.pendingSSHHostKeyTrustRequest?.message.contains("SHA256:old") == true)
        XCTAssertTrue(DebugLogger.shared.entries.contains {
            $0.level == .error && $0.message == "SSH host key changed; connection blocked"
        })
        // The old pin is untouched until the user explicitly trusts the new key.
        XCTAssertEqual(trustStore.trustedFingerprints(forHost: "forgejo-changed.example.com", port: 22).algorithms["ssh-ed25519"], "SHA256:old")
    }

    @MainActor
    func testAppStateCloneLFSHostKeyTrustPromptsHydrationOnlyRetry() async throws {
        // Clone succeeds, but Git LFS hydration (second SSH stack) presents an
        // unseen key type. The trust prompt must retry hydration alone — not
        // re-clone — and the repo must stay cloned.
        let repoInfo = LocalRepoInfo(branch: "main", commitSHA: "6666666666666666666666666666666666666666", changeCount: 0)
        let repository = FakeGitRepository(repoInfoResult: repoInfo)
        let trustError = GitLFSSSHHostKeyTrustError.unknownHostKey(
            host: "forgejo.example.com",
            port: 22,
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:lfs-second-stack",
            sawOtherKeyTypes: true
        )
        repository.cloneResults = [
            .success(LocalCloneResult(
                commitSHA: repoInfo.commitSHA,
                branch: "main",
                fileCount: 9,
                lfsTrustError: trustError
            ))
        ]
        let repo = RepoConfig(
            repoURL: "git@forgejo.example.com:team/notes.git",
            branch: "main",
            authorName: "Test User",
            authorEmail: "test@example.com",
            vaultFolderName: "SyncMD-SSHHostKey-LFS-\(UUID().uuidString)",
            authMethod: .sshKey,
            authUsername: "git"
        )
        let trustURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-Trust-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }
        let trustStore = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        let appState = AppState(
            gitRepositoryFactory: { _ in repository },
            sshHostKeyTrustStore: trustStore,
            loadPersistedState: false
        )
        appState.repos = [repo]

        await appState.clone(repoID: repo.id)

        XCTAssertEqual(repository.cloneRemoteURLs.count, 1)
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.operation, .hydrateLFS)
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.trustError, trustError)
        XCTAssertTrue(appState.repos.first?.isCloned ?? false)
        XCTAssertNil(appState.lastError)

        await appState.trustPendingSSHHostKeyAndRetry()

        XCTAssertNil(appState.pendingSSHHostKeyTrustRequest)
        XCTAssertEqual(repository.cloneRemoteURLs.count, 1, "hydrate retry must not re-clone")
        XCTAssertEqual(repository.hydrateLFSCallCount, 1)
        XCTAssertEqual(trustStore.trustedFingerprints(forHost: "forgejo.example.com", port: 22).algorithms["ssh-ed25519"], "SHA256:lfs-second-stack")
    }

    @MainActor
    func testAppStatePullSSHHostKeyFailurePromptsAndRetryUsesTrustedFingerprint() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let trustError = GitLFSSSHHostKeyTrustError.unknownHostKey(
            host: "forgejo-pull.example.com",
            port: 22,
            algorithm: "ssh-rsa",
            fingerprint: "SHA256:pull",
            sawOtherKeyTypes: false
        )
        fixture.repository.pullPlanError = LocalGitError.sshHostKeyTrustRequired(trustError)
        let trustURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-Trust-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }
        let trustStore = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            sshHostKeyTrustStore: trustStore,
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        let firstResult = await appState.pull(repoID: fixture.repoConfig.id)
        XCTAssertFalse(firstResult)
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.operation, .pull)
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.trustError, trustError)
        XCTAssertEqual(appState.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .failed)

        fixture.repository.pullPlanError = nil
        fixture.repository.pullPlanResult = PullPlan(
            action: .upToDate,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: fixture.repoConfig.gitState.commitSHA,
            hasLocalChanges: false,
            aheadBy: 0,
            behindBy: 0
        )
        await appState.trustPendingSSHHostKeyAndRetry()

        XCTAssertNil(appState.pendingSSHHostKeyTrustRequest)
        XCTAssertEqual(fixture.repository.pullPlanCallCount, 2)
        XCTAssertEqual(trustStore.trustedFingerprints(forHost: "forgejo-pull.example.com", port: 22).algorithms["ssh-rsa"], "SHA256:pull")
        XCTAssertEqual(appState.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .upToDate)
        // The pull trust retry also runs a hydration pass so LFS pointer
        // stubs left behind by a hydration trust failure are recovered even
        // when the retried pull reports up-to-date.
        XCTAssertEqual(fixture.repository.hydrateLFSCallCount, 1)
    }

    @MainActor
    func testAppStatePushCurrentBranchSSHHostKeyFailurePromptsAndRetry() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let trustError = GitLFSSSHHostKeyTrustError.changedHostKey(
            host: "forgejo-push.example.com",
            port: 2200,
            algorithm: "ssh-ed25519",
            expectedFingerprint: "SHA256:old-push",
            actualFingerprint: "SHA256:new-push"
        )
        fixture.repository.pushCurrentBranchResult = .failure(LocalGitError.sshHostKeyTrustRequired(trustError))
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main",
            commitSHA: fixture.repoConfig.gitState.commitSHA,
            changeCount: 0,
            syncState: .upToDate,
            statusEntries: []
        )
        let trustURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-Trust-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }
        let trustStore = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            sshHostKeyTrustStore: trustStore,
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]
        appState.syncStateByRepo[fixture.repoConfig.id] = .ahead

        let firstResult = await appState.pushCurrentBranch(repoID: fixture.repoConfig.id)
        XCTAssertFalse(firstResult)
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.operation, .pushCurrentBranch)
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.trustError, trustError)

        fixture.repository.pushCurrentBranchResult = .success(())
        await appState.trustPendingSSHHostKeyAndRetry()

        XCTAssertNil(appState.pendingSSHHostKeyTrustRequest)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 2)
        XCTAssertEqual(trustStore.trustedFingerprints(forHost: "forgejo-push.example.com", port: 2200).algorithms["ssh-ed25519"], "SHA256:new-push")
        XCTAssertEqual(appState.syncStateByRepo[fixture.repoConfig.id], .upToDate)
    }

    @MainActor
    func testAppStateCommitAndPushSSHHostKeyFailurePreservesCommitMessageOnRetry() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }
        let trustError = GitLFSSSHHostKeyTrustError.unknownHostKey(
            host: "forgejo-commit-push.example.com",
            port: 22,
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:commit-push",
            sawOtherKeyTypes: false
        )
        fixture.repository.commitAndPushResult = .failure(LocalGitError.sshHostKeyTrustRequired(trustError))
        let trustURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-Trust-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }
        let trustStore = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            sshHostKeyTrustStore: trustStore,
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        let firstResult = await appState.push(repoID: fixture.repoConfig.id, message: "sync notes")
        XCTAssertFalse(firstResult)
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.operation, .pushCommit(message: "sync notes"))
        XCTAssertEqual(appState.pendingSSHHostKeyTrustRequest?.trustError, trustError)
        XCTAssertEqual(fixture.repository.commitAndPushMessages, ["sync notes"])

        fixture.repository.commitAndPushResult = .success(LocalPushResult(commitSHA: "5555555555555555555555555555555555555555"))
        await appState.trustPendingSSHHostKeyAndRetry()

        XCTAssertNil(appState.pendingSSHHostKeyTrustRequest)
        XCTAssertEqual(fixture.repository.commitAndPushMessages, ["sync notes", "sync notes"])
        XCTAssertEqual(trustStore.trustedFingerprints(forHost: "forgejo-commit-push.example.com", port: 22).algorithms["ssh-ed25519"], "SHA256:commit-push")
        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, "5555555555555555555555555555555555555555")
    }

    @MainActor
    func testAppStateNonSSHHostKeyErrorsStillShowRegularErrorAlert() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.pullPlanError = LocalGitError.fetchFailed("network down")
        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        let result = await appState.pull(repoID: fixture.repoConfig.id)

        XCTAssertFalse(result)
        XCTAssertNil(appState.pendingSSHHostKeyTrustRequest)
        XCTAssertTrue(appState.showError)
        XCTAssertEqual(appState.lastError, LocalGitError.fetchFailed("network down").localizedDescription)
    }

    @MainActor
    func testAppStatePullWithRebaseUpdatesCommitAndOutcome() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let rebasedCommit = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        fixture.repository.pullPlanResult = PullPlan(
            action: .diverged,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            hasLocalChanges: false,
            aheadBy: 1,
            behindBy: 1
        )
        fixture.repository.rebaseResult = .success(LocalPullResult(updated: true, newCommitSHA: rebasedCommit))

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.pullWithRebase(repoID: fixture.repoConfig.id)
        await waitUntil { appState.changeCounts[fixture.repoConfig.id] != nil }

        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, rebasedCommit)
        XCTAssertEqual(appState.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .rebased)
    }

    @MainActor
    func testAppStatePullWithRebaseConflictStoresOutcome() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        fixture.repository.pullPlanResult = PullPlan(
            action: .diverged,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            hasLocalChanges: false,
            aheadBy: 1,
            behindBy: 1
        )
        fixture.repository.rebaseResult = .failure(LocalGitError.rebaseConflictsDetected)
        fixture.repository.conflictSessionResult = ConflictSession(kind: .rebase, unmergedPaths: ["README.md"])

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.pullWithRebase(repoID: fixture.repoConfig.id)

        XCTAssertEqual(appState.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .rebaseConflicts)
        XCTAssertEqual(appState.conflictSessionByRepo[fixture.repoConfig.id]?.kind, .rebase)
    }

    @MainActor
    func testAppStateLoadUnifiedDiffStoresDiffByRepo() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }

        let expectedDiff = UnifiedDiffResult(
            files: [
                GitFileDiff(
                    path: "Inbox.md",
                    oldPath: "Inbox.md",
                    newPath: "Inbox.md",
                    changeType: .modified,
                    isBinary: false,
                    patch: "diff --git a/Inbox.md b/Inbox.md\n"
                )
            ],
            rawPatch: "diff --git a/Inbox.md b/Inbox.md\n"
        )
        fixture.repository.diffResult = expectedDiff

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.loadUnifiedDiff(repoID: fixture.repoConfig.id)

        XCTAssertEqual(appState.diffByRepo[fixture.repoConfig.id], expectedDiff)
    }

    @MainActor
    func testAppStateLoadCommitHistoryStoresAndPaginatesByRepo() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let pageData = [
            GitCommitSummary(
                oid: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                shortOID: "aaaaaaa",
                message: "Third",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                authoredDate: Date(timeIntervalSince1970: 300)
            ),
            GitCommitSummary(
                oid: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                shortOID: "bbbbbbb",
                message: "Second",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                authoredDate: Date(timeIntervalSince1970: 200)
            ),
            GitCommitSummary(
                oid: "cccccccccccccccccccccccccccccccccccccccc",
                shortOID: "ccccccc",
                message: "First",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                authoredDate: Date(timeIntervalSince1970: 100)
            )
        ]

        fixture.repository.commitHistoryResult = pageData

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.loadCommitHistory(repoID: fixture.repoConfig.id, pageSize: 2, reset: true)

        XCTAssertEqual(appState.commitHistoryByRepo[fixture.repoConfig.id]?.map(\.oid), [
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        ])
        XCTAssertEqual(appState.commitHistoryHasMoreByRepo[fixture.repoConfig.id], true)

        await appState.loadCommitHistory(repoID: fixture.repoConfig.id, pageSize: 2, reset: false)

        XCTAssertEqual(appState.commitHistoryByRepo[fixture.repoConfig.id]?.count, 3)
        XCTAssertEqual(appState.commitHistoryHasMoreByRepo[fixture.repoConfig.id], false)
    }

    @MainActor
    func testExternalHEADInvalidatesSuspendedFirstPageAndDetailSuccess() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .externalHEAD, pagination: false, fails: false)
    }

    @MainActor
    func testExternalHEADInvalidatesSuspendedPaginationAndDetailSuccess() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .externalHEAD, pagination: true, fails: false)
    }

    @MainActor
    func testExternalHEADSuppressesSuspendedFirstPageAndDetailErrors() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .externalHEAD, pagination: false, fails: true)
    }

    @MainActor
    func testExternalHEADSuppressesSuspendedPaginationAndDetailErrors() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .externalHEAD, pagination: true, fails: true)
    }

    @MainActor
    func testHistoryResetInvalidatesSuspendedHistoryAndDetailSuccess() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .reset, pagination: true, fails: false)
    }

    @MainActor
    func testHistoryResetSuppressesSuspendedHistoryAndDetailErrors() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .reset, pagination: true, fails: true)
    }

    @MainActor
    func testRepositoryRemovalAndReaddRejectSuspendedCommitCacheSuccess() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .removal, pagination: true, fails: false)
    }

    @MainActor
    func testRepositoryRemovalAndReaddSuppressSuspendedCommitCacheErrors() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .removal, pagination: true, fails: true)
    }

    @MainActor
    func testWorkingCopyReplacementRejectsSuspendedCommitCacheSuccess() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .workingCopy, pagination: true, fails: false)
    }

    @MainActor
    func testReplacementRequestsRetainOwnershipAfterObsoleteCompletion() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .requestsOnly, pagination: false, fails: true)
    }

    @MainActor
    func testMissingGitResetRejectsSuspendedCommitCacheSuccess() async throws {
        try await verifySuspendedCommitCacheLoads(boundary: .missingGit, pagination: true, fails: false)
    }

    private enum CommitCacheBoundary { case externalHEAD, reset, removal, workingCopy, requestsOnly, missingGit }

    private func cacheSummary(_ oid: String) -> GitCommitSummary {
        GitCommitSummary(oid: oid, shortOID: String(oid.prefix(7)), message: oid,
                         authorName: "Tests", authorEmail: "tests@example.com",
                         authoredDate: Date(timeIntervalSince1970: 100))
    }

    private func cacheDetail(_ oid: String, message: String) -> GitCommitDetail {
        GitCommitDetail(oid: oid, message: message, authorName: "Tests", authorEmail: "tests@example.com",
                        authoredDate: Date(timeIntervalSince1970: 100), committerName: "Tests",
                        committerEmail: "tests@example.com", committedDate: Date(timeIntervalSince1970: 100),
                        parentOIDs: [], changedFiles: [])
    }

    @MainActor
    private func verifySuspendedCommitCacheLoads(boundary: CommitCacheBoundary, pagination: Bool, fails: Bool) async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let publicationGates = CommitCachePublicationGates()
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository },
                             reposFileURL: fixture.rootURL.appendingPathComponent("repos.json"), loadPersistedState: false,
                             commitCachePublicationHook: { _, oid in
                                 await publicationGates.wait(isDetail: oid != nil)
                             })
        var repo = fixture.repoConfig
        repo.branch = "automatic-sync"
        state.repos = [repo]
        let id = repo.id
        let oldOID = String(repeating: "a", count: 40)
        let currentOID = String(repeating: "f", count: 40)
        if pagination {
            state.commitHistoryByRepo[id] = [cacheSummary(oldOID)]
            state.commitHistoryHasMoreByRepo[id] = true
        }
        let oldHistoryGate = AsyncGate(), oldDetailGate = AsyncGate()
        let currentHistoryGate = AsyncGate(), currentDetailGate = AsyncGate()
        let oldHistoryStarted = expectation(description: "old history captured")
        let oldDetailStarted = expectation(description: "old detail captured")
        let currentHistoryStarted = expectation(description: "replacement history captured")
        let currentDetailStarted = expectation(description: "replacement detail captured")
        fixture.repository.scriptedHistoryResults = [
            fails ? .failure(LocalGitError.libgit2("obsolete history error")) : .success([cacheSummary(oldOID)]),
            .success([cacheSummary(currentOID)])
        ]
        // Use the SAME detail OID in old and replacement requests to verify
        // per-OID ownership as well as the repository epoch.
        fixture.repository.scriptedDetailResults = [
            fails ? .failure(LocalGitError.libgit2("obsolete detail error")) : .success(cacheDetail(oldOID, message: "obsolete")),
            .success(cacheDetail(oldOID, message: "current"))
        ]
        // Gate publication, NOT the fake Git operation: AppState's production
        // wrapper releases the shared repository lease before this seam.
        await publicationGates.configure(
            history: [(oldHistoryGate, oldHistoryStarted), (currentHistoryGate, currentHistoryStarted)],
            detail: [(oldDetailGate, oldDetailStarted), (currentDetailGate, currentDetailStarted)]
        )
        let oldHistory = Task { await state.loadCommitHistory(repoID: id, pageSize: 1, reset: !pagination) }
        await fulfillment(of: [oldHistoryStarted], timeout: 2)
        let oldDetail = Task { await state.loadCommitDetail(repoID: id, oid: oldOID) }
        await fulfillment(of: [oldDetailStarted], timeout: 2)
        XCTAssertEqual(fixture.repository.historyRequests.first?.skip, pagination ? 1 : 0)

        switch boundary {
        case .externalHEAD:
            fixture.repository.repoInfoResult = LocalRepoInfo(branch: "external", commitSHA: currentOID, changeCount: 0)
            state.detectChanges(repoID: id)
            await waitUntil { state.repo(id: id)?.gitState.commitSHA == currentOID }
            XCTAssertEqual(state.repo(id: id)?.gitState.branch, "external")
        case .reset, .requestsOnly:
            break // The replacement history invocation below is the boundary.
        case .removal:
            let beforeRemoval = fixture.snapshot()
            await state.removeRepo(id: id)
            XCTAssertNil(state.repo(id: id))
            XCTAssertNil(state.commitHistoryByRepo[id])
            XCTAssertNil(state.commitDetailByRepo[id])
            // Default removal keeps user bytes; exclude our settings JSON.
            XCTAssertEqual(fixture.snapshot().filter { $0.key != "repos.json" },
                           beforeRemoval.filter { $0.key != "repos.json" })
            state.repos = [repo] // Same UUID and HEAD: the tombstone must survive.
        case .workingCopy:
            state.updateRepo(id: id) { $0.vaultFolderName += "-replacement" }
        case .missingGit:
            fixture.repository.hasGitDirectoryValue = false
            state.validateClonedRepos()
            XCTAssertEqual(state.repo(id: id)?.isCloned, false)
            fixture.repository.hasGitDirectoryValue = true
            state.repos = [repo]
        }
        let currentHistory = Task {
            await state.loadCommitHistory(repoID: id, pageSize: 1, reset: boundary == .reset)
        }
        await fulfillment(of: [currentHistoryStarted], timeout: 2)
        let currentDetail = Task { await state.loadCommitDetail(repoID: id, oid: oldOID) }
        await fulfillment(of: [currentDetailStarted], timeout: 2)
        XCTAssertEqual(fixture.repository.historyRequests.last?.skip, 0)
        // Old tasks finish while replacements remain suspended. They must not
        // publish, overwrite an unrelated UI error, or release new ownership.
        state.lastError = "current UI error"
        state.showError = false
        await oldHistoryGate.open()
        await oldDetailGate.open()
        await oldHistory.value
        await oldDetail.value
        XCTAssertNil(state.commitHistoryByRepo[id])
        XCTAssertNil(state.commitHistoryHasMoreByRepo[id])
        XCTAssertNil(state.commitDetailByRepo[id])
        XCTAssertEqual(state.lastError, "current UI error")
        XCTAssertFalse(state.showError)

        // Current detail completes BEFORE current reset/history: history success
        // must not wipe a detail loaded in the new epoch.
        await currentDetailGate.open()
        await currentDetail.value
        XCTAssertEqual(state.commitDetailByRepo[id]?[oldOID]?.message, "current")
        await currentHistoryGate.open()
        await currentHistory.value
        XCTAssertEqual(state.commitHistoryByRepo[id]?.map(\.oid), [currentOID])
        XCTAssertEqual(state.commitHistoryHasMoreByRepo[id], true)
        XCTAssertEqual(state.commitDetailByRepo[id]?[oldOID]?.message, "current")
        XCTAssertEqual(state.lastError, "current UI error")
        XCTAssertFalse(state.showError)
        XCTAssertEqual(state.repo(id: id)?.branch, "automatic-sync")
        XCTAssertEqual(state.repo(id: id)?.assist, repo.assist)
        // Ordinary next-page and different-OID loads remain functional.
        await state.loadCommitHistory(repoID: id, pageSize: 1)
        XCTAssertEqual(fixture.repository.historyRequests.last?.skip, 1)
        XCTAssertEqual(state.commitHistoryByRepo[id]?.map(\.oid), [currentOID])
        XCTAssertEqual(state.commitHistoryHasMoreByRepo[id], false)
        fixture.repository.commitDetailResultByOID[currentOID] = cacheDetail(currentOID, message: "another detail")
        await state.loadCommitDetail(repoID: id, oid: currentOID)
        XCTAssertEqual(state.commitDetailByRepo[id]?[currentOID]?.message, "another detail")
        XCTAssertEqual(state.commitDetailByRepo[id]?[oldOID]?.message, "current")
    }

    @MainActor
    func testCurrentCommitCacheErrorsStillPublish() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository },
                             reposFileURL: fixture.rootURL.appendingPathComponent("repos.json"), loadPersistedState: false)
        state.repos = [fixture.repoConfig]
        fixture.repository.scriptedHistoryResults = [.failure(LocalGitError.libgit2("current history error"))]
        await state.loadCommitHistory(repoID: fixture.repoConfig.id, reset: true)
        XCTAssertTrue(state.showError)
        XCTAssertTrue(state.lastError?.contains("current history error") == true)
        XCTAssertEqual(state.commitHistoryByRepo[fixture.repoConfig.id]?.count, 0)
        XCTAssertEqual(state.commitHistoryHasMoreByRepo[fixture.repoConfig.id], false)
        state.showError = false
        fixture.repository.scriptedDetailResults = [.failure(LocalGitError.libgit2("current detail error"))]
        await state.loadCommitDetail(repoID: fixture.repoConfig.id, oid: "missing")
        XCTAssertTrue(state.showError)
        XCTAssertTrue(state.lastError?.contains("current detail error") == true)
    }

    @MainActor
    func testAppStateSaveApplyPopStashDelegatesToGitRepository() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.saveStash(repoID: fixture.repoConfig.id, message: "WIP", includeUntracked: true)
        await appState.applyStash(repoID: fixture.repoConfig.id, index: 0, reinstateIndex: false)
        await appState.popStash(repoID: fixture.repoConfig.id, index: 0, reinstateIndex: false)

        XCTAssertEqual(fixture.repository.savedStashes.count, 1)
        XCTAssertEqual(fixture.repository.savedStashes.first?.message, "WIP")
        XCTAssertEqual(fixture.repository.appliedStashIndices, [0])
        XCTAssertEqual(fixture.repository.poppedStashIndices, [0])
    }

    @MainActor
    func testAppStateTagLifecycleDelegatesToGitRepository() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        // Create lightweight
        await appState.createTag(repoID: fixture.repoConfig.id, name: "v1.0")
        XCTAssertEqual(fixture.repository.createdTags.count, 1)
        XCTAssertEqual(fixture.repository.createdTags.first?.name, "v1.0")
        XCTAssertNil(fixture.repository.createdTags.first?.message)

        // Create annotated
        await appState.createTag(repoID: fixture.repoConfig.id, name: "v2.0", message: "Release 2")
        XCTAssertEqual(fixture.repository.createdTags.count, 2)
        XCTAssertEqual(fixture.repository.createdTags[1].message, "Release 2")

        // Push
        await appState.pushTag(repoID: fixture.repoConfig.id, name: "v1.0")
        XCTAssertEqual(fixture.repository.pushedTagNames, ["v1.0"])

        // Delete
        await appState.deleteTag(repoID: fixture.repoConfig.id, name: "v1.0")
        XCTAssertEqual(fixture.repository.deletedTagNames, ["v1.0"])
    }

    @MainActor
    func testAppStateLoadTagsStoresTagsByRepo() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        fixture.repository.tagsResult = [
            GitTag(name: "refs/tags/v1.0", oid: "aabb", kind: .lightweight, message: nil, targetOID: "ccdd"),
            GitTag(name: "refs/tags/v2.0", oid: "eeff", kind: .annotated, message: "Release 2", targetOID: "1122")
        ]

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.loadTags(repoID: fixture.repoConfig.id)

        XCTAssertEqual(appState.tagsByRepo[fixture.repoConfig.id]?.count, 2)
        XCTAssertEqual(appState.tagsByRepo[fixture.repoConfig.id]?.first?.shortName, "v1.0")
    }

    @MainActor
    func testAppStateDropStashDelegatesToGitRepository() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        fixture.repository.stashEntriesResult = [
            GitStashEntry(index: 0, oid: "aabbcc", message: "WIP: feature")
        ]

        await appState.dropStash(repoID: fixture.repoConfig.id, index: 0)

        XCTAssertEqual(fixture.repository.droppedStashIndices, [0])
        XCTAssertTrue(fixture.repository.stashEntriesResult.isEmpty)
    }

    @MainActor
    func testAppStateLoadCommitDetailStoresByRepoAndOID() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        fixture.repository.commitDetailResultByOID[oid] = GitCommitDetail(
            oid: oid,
            message: "Add README",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com",
            authoredDate: Date(timeIntervalSince1970: 100),
            committerName: "SyncMD Tests",
            committerEmail: "tests@example.com",
            committedDate: Date(timeIntervalSince1970: 100),
            parentOIDs: [],
            changedFiles: [
                GitCommitFileChange(path: "README.md", oldPath: nil, newPath: "README.md", changeType: .added)
            ]
        )

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.loadCommitDetail(repoID: fixture.repoConfig.id, oid: oid)

        XCTAssertEqual(appState.commitDetailByRepo[fixture.repoConfig.id]?[oid]?.message, "Add README")
    }

    @MainActor
    func testAppStateStageAndUnstageDelegateToGitRepository() async throws {
        let fixture = try GitFixtureFactory.make(state: .dirty)
        defer { fixture.cleanup() }

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.stageFile(repoID: fixture.repoConfig.id, path: "Inbox.md")
        await appState.unstageFile(repoID: fixture.repoConfig.id, path: "Inbox.md")

        XCTAssertEqual(fixture.repository.stagedPaths, ["Inbox.md"])
        XCTAssertEqual(fixture.repository.unstagedPaths, ["Inbox.md"])
    }

    @MainActor
    func testAppStateLoadBranchesStoresInventoryByRepo() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let expected = BranchInventory(
            local: [
                GitBranchInfo(
                    name: "refs/heads/main",
                    shortName: "main",
                    scope: .local,
                    isCurrent: true,
                    upstreamShortName: "origin/main",
                    aheadBy: 0,
                    behindBy: 0
                )
            ],
            remote: [
                GitBranchInfo(
                    name: "refs/remotes/origin/main",
                    shortName: "origin/main",
                    scope: .remote,
                    isCurrent: false,
                    upstreamShortName: nil,
                    aheadBy: nil,
                    behindBy: nil
                )
            ],
            detachedHeadOID: nil
        )

        fixture.repository.branchInventoryResult = expected

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.loadBranches(repoID: fixture.repoConfig.id)

        XCTAssertEqual(appState.branchesByRepo[fixture.repoConfig.id], expected)
    }

    /// Issue #67: Fetch used to succeed silently. It must refresh the branch
    /// inventory (so behind counts appear) and report what it found.
    @MainActor
    func testFetchRemoteRefreshesBranchesAndReportsNewCommits() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let inventory = BranchInventory(
            local: [
                GitBranchInfo(
                    name: "refs/heads/main",
                    shortName: "main",
                    scope: .local,
                    isCurrent: true,
                    upstreamShortName: "origin/main",
                    aheadBy: 0,
                    behindBy: 3
                )
            ],
            remote: [],
            detachedHeadOID: nil
        )
        fixture.repository.branchInventoryResult = inventory

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]
        let repoID = fixture.repoConfig.id

        let ok = await appState.fetchRemote(repoID: repoID)

        XCTAssertTrue(ok)
        XCTAssertFalse(appState.isSyncing)
        XCTAssertEqual(appState.branchesByRepo[repoID], inventory)
        XCTAssertEqual(appState.fetchResultByRepo[repoID]?.title, "3 new commits")
        XCTAssertEqual(appState.currentToast?.title, "3 new commits")
    }

    @MainActor
    func testFetchResultToastDescribesEachOutcome() {
        XCTAssertEqual(
            AppState.fetchResultToast(branch: "main", upstream: "origin/main", ahead: 0, behind: 0).title,
            "Up to date"
        )
        XCTAssertEqual(
            AppState.fetchResultToast(branch: "main", upstream: "origin/main", ahead: 0, behind: 1).title,
            "1 new commit"
        )
        let diverged = AppState.fetchResultToast(branch: "main", upstream: "origin/main", ahead: 2, behind: 4)
        XCTAssertEqual(diverged.title, "4 new commits")
        XCTAssertEqual(diverged.detail, "main has diverged from the remote. Pull to reconcile.")
        XCTAssertEqual(
            AppState.fetchResultToast(branch: "feature", upstream: nil, ahead: 0, behind: 0).title,
            "Fetched"
        )
    }

    @MainActor
    func testAppStateCreateSwitchDeleteBranchDelegatesToGitRepository() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.createBranch(repoID: fixture.repoConfig.id, name: "feature")
        await appState.switchBranch(repoID: fixture.repoConfig.id, name: "feature")
        await appState.deleteBranch(repoID: fixture.repoConfig.id, name: "feature")

        XCTAssertEqual(fixture.repository.createdBranches, ["feature"])
        XCTAssertEqual(fixture.repository.switchedBranches, ["feature"])
        XCTAssertEqual(fixture.repository.deletedBranches, ["feature"])
    }

    /// Issue #201: picking a remote-only branch checks it out as a local
    /// tracking branch and records the new branch on the repo.
    @MainActor
    func testAppStateCheckoutRemoteBranchDelegatesAndAdoptsLocalBranch() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let appState = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        appState.repos = [fixture.repoConfig]

        await appState.checkoutRemoteBranch(repoID: fixture.repoConfig.id, remoteName: "origin/feature-x")

        XCTAssertNil(appState.lastError)
        XCTAssertEqual(fixture.repository.checkedOutRemoteBranches, ["origin/feature-x"])
        XCTAssertTrue(fixture.repository.switchedBranches.isEmpty)
        XCTAssertEqual(appState.repo(id: fixture.repoConfig.id)?.gitState.branch, "feature-x")
        XCTAssertFalse(appState.isSyncing)
    }

    /// Issue #201: the branch picker lists remote branches that no local
    /// branch has the name of or tracks, and only those.
    func testBranchInventoryRemoteOnlySkipsBranchesWithLocalCounterpart() {
        func local(_ name: String, upstream: String? = nil) -> GitBranchInfo {
            GitBranchInfo(name: "refs/heads/\(name)", shortName: name, scope: .local, isCurrent: false,
                          upstreamShortName: upstream, aheadBy: nil, behindBy: nil)
        }
        func remote(_ name: String) -> GitBranchInfo {
            GitBranchInfo(name: "refs/remotes/\(name)", shortName: name, scope: .remote, isCurrent: false,
                          upstreamShortName: nil, aheadBy: nil, behindBy: nil)
        }
        let inventory = BranchInventory(
            local: [local("main", upstream: "origin/main"), local("notes", upstream: "origin/renamed-notes"), local("draft")],
            remote: [remote("origin/main"), remote("origin/renamed-notes"), remote("origin/draft"),
                     remote("origin/desktop/feature-x"), remote("origin/HEAD"), remote("origin/new")],
            detachedHeadOID: nil
        )
        XCTAssertEqual(inventory.remoteOnly.map(\.shortName), ["origin/desktop/feature-x", "origin/new"])
        XCTAssertEqual(remote("origin/desktop/feature-x").localNameForRemote, "desktop/feature-x")
        XCTAssertNil(local("main").localNameForRemote)
    }

    @MainActor
    func testAppStateMergeBranchUpdatesCommitFromResult() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let mergedSHA = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        fixture.repository.mergeResult = MergeResult(kind: .fastForwarded, sourceBranch: "feature", newCommitSHA: mergedSHA)

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.mergeBranch(repoID: fixture.repoConfig.id, from: "feature")
        await waitUntil { appState.changeCounts[fixture.repoConfig.id] != nil }

        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, mergedSHA)
    }

    @MainActor
    func testAppStateRevertCommitUpdatesCommitOnSuccessfulRevert() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let revertedSHA = "dddddddddddddddddddddddddddddddddddddddd"
        fixture.repository.revertResult = RevertResult(
            kind: .reverted,
            targetOID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            newCommitSHA: revertedSHA
        )

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.revertCommit(repoID: fixture.repoConfig.id, oid: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", message: "Revert")
        await waitUntil { appState.changeCounts[fixture.repoConfig.id] != nil }

        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, revertedSHA)
    }

    @MainActor
    func testAppStateCompleteMergeUpdatesCommitFromResult() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let finalizedSHA = "cccccccccccccccccccccccccccccccccccccccc"
        fixture.repository.mergeFinalizeResult = MergeFinalizeResult(newCommitSHA: finalizedSHA)

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.completeMerge(repoID: fixture.repoConfig.id, message: "Resolve merge")
        await waitUntil { appState.changeCounts[fixture.repoConfig.id] != nil }

        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, finalizedSHA)
    }

    @MainActor
    func testAppStateCompleteMergeFetchesAndMergesMovedRemoteBeforePush() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.mergeFinalizeResult = MergeFinalizeResult(newCommitSHA: "cccccccccccccccccccccccccccccccccccccccc")
        let integratedSHA = "dddddddddddddddddddddddddddddddddddddddd"
        fixture.repository.mergeResult = MergeResult(kind: .mergeCommitted, sourceBranch: "origin/main", newCommitSHA: integratedSHA)
        let appState = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        appState.repos = [fixture.repoConfig]

        await appState.completeMerge(repoID: fixture.repoConfig.id, message: "Resolve")

        XCTAssertEqual(fixture.repository.fetchRemoteCallCount, 1)
        XCTAssertEqual(fixture.repository.mergeBranchCallCount, 1)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 1)
        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, integratedSHA)
    }

    @MainActor
    func testAppStateCompleteMergeWithoutPushCommitsLocallyOnly() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let sha = "cccccccccccccccccccccccccccccccccccccccc"
        fixture.repository.mergeFinalizeResult = MergeFinalizeResult(newCommitSHA: sha)
        let appState = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        appState.repos = [fixture.repoConfig]

        await appState.completeMerge(repoID: fixture.repoConfig.id, message: "Resolve", push: false)

        XCTAssertEqual(fixture.repository.completeMergeCallCount, 1)
        XCTAssertEqual(fixture.repository.fetchRemoteCallCount, 0)
        XCTAssertEqual(fixture.repository.mergeBranchCallCount, 0)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 0)
        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, sha)
        XCTAssertNotEqual(appState.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .failed)
    }

    @MainActor
    func testAppStateCompleteMergeRejectedPushKeepsMergeAndExplainsNextStep() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let sha = "cccccccccccccccccccccccccccccccccccccccc"
        fixture.repository.mergeFinalizeResult = MergeFinalizeResult(newCommitSHA: sha)
        fixture.repository.pushCurrentBranchResult = .failure(LocalGitError.libgit2("rejected: non-fast-forward"))
        let appState = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        appState.repos = [fixture.repoConfig]

        await appState.completeMerge(repoID: fixture.repoConfig.id, message: "Resolve")

        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, sha)
        let outcome = try XCTUnwrap(appState.pullOutcomeByRepo[fixture.repoConfig.id])
        XCTAssertEqual(outcome.kind, .failed)
        XCTAssertTrue(outcome.message.contains("saved on this device"))
        XCTAssertTrue(outcome.message.contains("Pull"))
    }

    @MainActor
    func testAppStateCompleteMergeNewRemoteConflictsSkipPushAndKeepResolvedMerge() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let sha = "cccccccccccccccccccccccccccccccccccccccc"
        fixture.repository.mergeFinalizeResult = MergeFinalizeResult(newCommitSHA: sha)
        fixture.repository.mergeBranchError = LocalGitError.mergeConflictsDetected
        let appState = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        appState.repos = [fixture.repoConfig]

        await appState.completeMerge(repoID: fixture.repoConfig.id, message: "Resolve")

        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 0)
        XCTAssertEqual(appState.repos.first?.gitState.commitSHA, sha)
        XCTAssertEqual(appState.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .diverged)
    }

    @MainActor
    func testAppStateMergeWithRemoteFetchesFirst() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let appState = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        appState.repos = [fixture.repoConfig]

        await appState.mergeWithRemote(repoID: fixture.repoConfig.id)

        XCTAssertEqual(fixture.repository.fetchRemoteCallCount, 1)
        XCTAssertEqual(fixture.repository.mergeBranchCallCount, 1)
    }

    @MainActor
    func testCommitSelectedDuringMergeWithPushOffDoesNotPush() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.mergeFinalizeResult = MergeFinalizeResult(newCommitSHA: "cccccccccccccccccccccccccccccccccccccccc")
        let appState = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        appState.repos = [fixture.repoConfig]
        appState.conflictSessionByRepo[fixture.repoConfig.id] = ConflictSession(kind: .merge, unmergedPaths: [])

        _ = await appState.commitSelected(repoID: fixture.repoConfig.id, included: [], message: "Merge", push: false)

        XCTAssertEqual(fixture.repository.completeMergeCallCount, 1)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 0)
    }

    @MainActor
    func testAppStateAbortMergeDelegatesToGitRepository() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]
        appState.setPullOutcome(repoID: fixture.repoConfig.id, kind: .diverged, message: "Merge has conflicts — tap a conflicted file to resolve")
        let otherRepoID = UUID()
        appState.setPullOutcome(repoID: otherRepoID, kind: .failed, message: "Other vault error")

        await appState.abortMerge(repoID: fixture.repoConfig.id)

        XCTAssertTrue(fixture.repository.didAbortMerge)
        XCTAssertNil(appState.pullOutcomeByRepo[fixture.repoConfig.id], "A successful abort must remove the stale conflict instruction")
        XCTAssertEqual(appState.pullOutcomeByRepo[otherRepoID]?.message, "Other vault error")
    }

    @MainActor
    func testAppStateLoadConflictSessionStoresByRepo() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        fixture.repository.conflictSessionResult = ConflictSession(
            kind: .merge,
            unmergedPaths: ["README.md", "notes/today.md"]
        )

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.loadConflictSession(repoID: fixture.repoConfig.id)

        XCTAssertEqual(appState.conflictSessionByRepo[fixture.repoConfig.id]?.kind, .merge)
        XCTAssertEqual(appState.conflictSessionByRepo[fixture.repoConfig.id]?.unmergedPaths, ["README.md", "notes/today.md"])
    }

    @MainActor
    func testAppStateResolveConflictFileDelegatesToGitRepository() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        fixture.repository.conflictSessionResult = ConflictSession(kind: .merge, unmergedPaths: ["README.md"])

        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]

        await appState.resolveConflictFile(repoID: fixture.repoConfig.id, path: "README.md", strategy: .ours)

        XCTAssertEqual(fixture.repository.resolvedConflicts.count, 1)
        XCTAssertEqual(fixture.repository.resolvedConflicts.first?.path, "README.md")
        XCTAssertEqual(fixture.repository.resolvedConflicts.first?.strategy, .ours)
    }

    func testLocalGitServiceDiscardAllChangesRestoresStagedAndWorkingTreeEdits() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-DiscardAll")
        defer { try? fm.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        let noteURL = repoURL.appendingPathComponent("Note.md")
        let deletedURL = repoURL.appendingPathComponent("Deleted.md")
        try "committed\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try "deleted original\n".write(to: deletedURL, atomically: true, encoding: .utf8)
        try await service.stageAll()
        let originalSHA = try await service.commitLocal(
            message: "Initial", authorName: "Tests", authorEmail: "tests@example.com"
        )
        try "staged\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        try "unstaged\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try fm.removeItem(at: deletedURL)
        try await service.stage(path: "Deleted.md")
        let addedURL = repoURL.appendingPathComponent("Added.md")
        try "added\n".write(to: addedURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Added.md")
        let untrackedURL = repoURL.appendingPathComponent("Untracked.md")
        try "untracked\n".write(to: untrackedURL, atomically: true, encoding: .utf8)
        let ignoredURL = repoURL.appendingPathComponent("Ignored.md")
        try "Ignored.md\n".write(to: repoURL.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
        try "ignored\n".write(to: ignoredURL, atomically: true, encoding: .utf8)
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".git/index.lock").path))

        try await service.discardAllChanges()

        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "committed\n")
        XCTAssertEqual(try String(contentsOf: deletedURL, encoding: .utf8), "deleted original\n")
        XCTAssertFalse(fm.fileExists(atPath: addedURL.path))
        XCTAssertFalse(fm.fileExists(atPath: untrackedURL.path))
        XCTAssertEqual(try String(contentsOf: ignoredURL, encoding: .utf8), "ignored\n")
        let info = try await service.repoInfo()
        XCTAssertEqual(info.commitSHA, originalSHA)
        XCTAssertTrue(info.statusEntries.isEmpty, "Discard must restore both the index and the working tree")
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".git/index.lock").path))
    }

    func testLocalGitServiceDiscardAllChangesWaitsForConcurrentIndexWriter() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-DiscardIndexLock")
        defer { try? fm.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        let noteURL = repoURL.appendingPathComponent("Note.md")
        try "committed\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        let originalSHA = try await service.commitLocal(
            message: "Initial", authorName: "Tests", authorEmail: "tests@example.com"
        )
        try "local edit\n".write(to: noteURL, atomically: true, encoding: .utf8)
        let lockHeld = expectation(description: "Concurrent index writer holds index.lock")
        let releaseLock = DispatchSemaphore(value: 0)
        defer { releaseLock.signal() }
        let writer = LocalGitService(localURL: repoURL, stageAllAfterIndexLock: {
            lockHeld.fulfill()
            releaseLock.wait()
        })
        let writeTask = Task { try await writer.stageAll() }
        await fulfillment(of: [lockHeld], timeout: 5)
        let unlockTask = Task.detached {
            try? await Task.sleep(for: .milliseconds(500))
            releaseLock.signal()
        }

        do {
            try await service.discardAllChanges()
        } catch {
            XCTFail("Discard should wait for a short-lived index lock, not fail: \(error.localizedDescription)")
        }
        await unlockTask.value
        try await writeTask.value

        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "committed\n")
        let info = try await service.repoInfo()
        XCTAssertEqual(info.commitSHA, originalSHA)
        XCTAssertTrue(info.statusEntries.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".git/index.lock").path))
    }

    /// Issue #66: a lingering index.lock can be detected and, once confirmed,
    /// removed in-app — but never while it is fresh or after it changed.
    func testLocalGitServiceRemovesOnlyConfirmedStaleIndexLock() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-StaleIndexLock")
        defer { try? fm.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        let lockURL = repoURL.appendingPathComponent(".git/index.lock")

        let noLock = await service.indexLockStatus()
        XCTAssertNil(noLock)

        try Data("interrupted writer\n".utf8).write(to: lockURL)
        let old = Date().addingTimeInterval(-120)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: lockURL.path)
        let maybeStatus = await service.indexLockStatus()
        let status = try XCTUnwrap(maybeStatus)
        XCTAssertEqual(
            URL(fileURLWithPath: status.lockPath).resolvingSymlinksInPath(),
            lockURL.resolvingSymlinksInPath()
        )

        // A lock that is brand new relative to "now" may belong to an active writer.
        do {
            try await service.removeStaleIndexLock(expected: status, now: old.addingTimeInterval(1))
            XCTFail("A fresh lock must not be removed")
        } catch LocalGitError.indexLocked {}
        XCTAssertTrue(fm.fileExists(atPath: lockURL.path))

        // A lock that changed since the user confirmed is someone else's.
        let changed = GitIndexLockStatus(lockPath: status.lockPath, modifiedAt: status.modifiedAt, size: status.size + 1)
        do {
            try await service.removeStaleIndexLock(expected: changed)
            XCTFail("A lock that changed since confirmation must not be removed")
        } catch LocalGitError.indexLocked {}
        XCTAssertTrue(fm.fileExists(atPath: lockURL.path))

        try await service.removeStaleIndexLock(expected: status)
        XCTAssertFalse(fm.fileExists(atPath: lockURL.path))
        let cleared = await service.indexLockStatus()
        XCTAssertNil(cleared)

        // Git works again: staging needs the index lock.
        try "after\n".write(to: repoURL.appendingPathComponent("Note.md"), atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
    }

    @MainActor
    func testAppStateSurfacesAndRemovesStaleIndexLock() async throws {
        let fm = FileManager.default
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let appState = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            loadPersistedState: false
        )
        appState.repos = [fixture.repoConfig]
        let repoID = fixture.repoConfig.id
        let vaultURL = try XCTUnwrap(appState.vaultURL(for: repoID))
        let gitDir = vaultURL.appendingPathComponent(".git", isDirectory: true)
        try fm.createDirectory(at: gitDir, withIntermediateDirectories: true)
        let lockURL = gitDir.appendingPathComponent("index.lock")
        try Data().write(to: lockURL)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: lockURL.path)

        await appState.refreshIndexLockStatus(repoID: repoID)
        XCTAssertNotNil(appState.indexLockByRepo[repoID])

        let removed = await appState.removeStaleIndexLock(repoID: repoID)

        XCTAssertTrue(removed)
        XCTAssertFalse(fm.fileExists(atPath: lockURL.path))
        XCTAssertNil(appState.indexLockByRepo[repoID])
        XCTAssertEqual(appState.currentToast?.title, "Lock removed")
    }

    func testLocalGitServiceDiscardChangesPreservesFilesAndExistingIndexLock() async throws {
        let fm = FileManager.default
        for discardAll in [false, true] {
            let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-DiscardPersistentLock")
            defer { try? fm.removeItem(at: repoURL) }
            let service = LocalGitService(localURL: repoURL)
            let noteURL = repoURL.appendingPathComponent("Note.md")
            try "committed\n".write(to: noteURL, atomically: true, encoding: .utf8)
            try await service.stage(path: "Note.md")
            let originalSHA = try await service.commitLocal(
                message: "Initial", authorName: "Tests", authorEmail: "tests@example.com"
            )
            try "staged\n".write(to: noteURL, atomically: true, encoding: .utf8)
            try await service.stage(path: "Note.md")
            try "unstaged\n".write(to: noteURL, atomically: true, encoding: .utf8)
            let indexURL = repoURL.appendingPathComponent(".git/index")
            let originalIndex = try Data(contentsOf: indexURL)
            let lockURL = repoURL.appendingPathComponent(".git/index.lock")
            let lockBytes = Data("another Git writer's lock\n".utf8)
            try lockBytes.write(to: lockURL, options: .withoutOverwriting)

            do {
                if discardAll {
                    try await service.discardAllChanges()
                } else {
                    try await service.discardChanges(path: "Note.md")
                }
                XCTFail("Discard must not bypass another Git writer's lock")
            } catch LocalGitError.indexLocked {
                XCTAssertEqual(try Data(contentsOf: lockURL), lockBytes, "Never delete an unknown or active lock")
            } catch {
                XCTFail("Expected an actionable index-lock error, got \(error)")
            }

            XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "unstaged\n", "Lock failure must not change file contents")
            XCTAssertEqual(try Data(contentsOf: indexURL), originalIndex)
            let info = try await service.repoInfo()
            XCTAssertEqual(info.commitSHA, originalSHA)
        }
    }

    func testLocalGitServiceDiscardChangesRefreshesIndexAfterWaitingForWriter() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-DiscardFileIndexLock")
        defer { try? fm.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        let noteURL = repoURL.appendingPathComponent("Note.md")
        let otherURL = repoURL.appendingPathComponent("Other.md")
        try "committed\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try "other committed\n".write(to: otherURL, atomically: true, encoding: .utf8)
        try await service.stageAll()
        _ = try await service.commitLocal(message: "Initial", authorName: "Tests", authorEmail: "tests@example.com")
        try "local edit\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try "other staged\n".write(to: otherURL, atomically: true, encoding: .utf8)
        let lockHeld = expectation(description: "Other file is staged by a concurrent writer")
        let releaseLock = DispatchSemaphore(value: 0)
        defer { releaseLock.signal() }
        let writer = LocalGitService(localURL: repoURL, stageAllAfterIndexLock: {
            lockHeld.fulfill()
            releaseLock.wait()
        })
        let writeTask = Task { try await writer.stageAll() }
        await fulfillment(of: [lockHeld], timeout: 5)
        let unlockTask = Task.detached {
            try? await Task.sleep(for: .milliseconds(500))
            releaseLock.signal()
        }

        let discardTask = Task { try await service.discardChanges(path: "Note.md") }
        await unlockTask.value
        try await writeTask.value
        try await discardTask.value

        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "committed\n")
        XCTAssertEqual(try String(contentsOf: otherURL, encoding: .utf8), "other staged\n")
        let info = try await service.repoInfo()
        XCTAssertEqual(info.statusEntries.map(\.path), ["Other.md"])
        XCTAssertEqual(info.statusEntries.first?.indexStatus, .modified, "Keep the other writer's newly staged changes")
        XCTAssertNil(info.statusEntries.first?.workTreeStatus)
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".git/index.lock").path))
    }

    func testLocalGitServiceDiscardChangesCancelledWhileWaitingPreservesFilesAndLock() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-DiscardCancellation")
        defer { try? fm.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        let noteURL = repoURL.appendingPathComponent("Note.md")
        try "committed\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        _ = try await service.commitLocal(message: "Initial", authorName: "Tests", authorEmail: "tests@example.com")
        try "local edit\n".write(to: noteURL, atomically: true, encoding: .utf8)
        let indexURL = repoURL.appendingPathComponent(".git/index")
        let originalIndex = try Data(contentsOf: indexURL)
        let lockURL = repoURL.appendingPathComponent(".git/index.lock")
        let lockBytes = Data("another Git writer's lock\n".utf8)
        try lockBytes.write(to: lockURL, options: .withoutOverwriting)
        let discard = Task { try await service.discardAllChanges() }
        try await Task.sleep(for: .milliseconds(100))
        discard.cancel()

        do {
            try await discard.value
            XCTFail("Cancelled discard must stop before modifying files")
        } catch is CancellationError {
            // Expected: cancellation interrupts lock waiting, not a checkout.
        } catch {
            XCTFail("Expected cancellation, got \(error)")
        }

        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "local edit\n")
        XCTAssertEqual(try Data(contentsOf: indexURL), originalIndex)
        XCTAssertEqual(try Data(contentsOf: lockURL), lockBytes)
    }

    func testLocalGitServiceDiscardChangesHandlesDeletedNewAndLiteralPaths() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-DiscardFileKinds")
        defer { try? fm.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        let literalURL = repoURL.appendingPathComponent("Note[1].md")
        let otherURL = repoURL.appendingPathComponent("Note1.md")
        let deletedURL = repoURL.appendingPathComponent("Deleted.md")
        for fileURL in [literalURL, otherURL, deletedURL] {
            try "committed\n".write(to: fileURL, atomically: true, encoding: .utf8)
        }
        try await service.stageAll()
        _ = try await service.commitLocal(message: "Initial", authorName: "Tests", authorEmail: "tests@example.com")
        try "literal edit\n".write(to: literalURL, atomically: true, encoding: .utf8)
        try "other edit\n".write(to: otherURL, atomically: true, encoding: .utf8)
        try fm.removeItem(at: deletedURL)
        try await service.stageAll()
        for path in ["Added.md", "Untracked.md"] {
            let fileURL = repoURL.appendingPathComponent(path)
            try "new\n".write(to: fileURL, atomically: true, encoding: .utf8)
            if path == "Added.md" { try await service.stage(path: path) }
            try await service.discardChanges(path: path)
            XCTAssertFalse(fm.fileExists(atPath: fileURL.path))
        }

        try await service.discardChanges(path: "Note[1].md")
        try await service.discardChanges(path: "Deleted.md")

        XCTAssertEqual(try String(contentsOf: literalURL, encoding: .utf8), "committed\n")
        XCTAssertEqual(try String(contentsOf: deletedURL, encoding: .utf8), "committed\n")
        XCTAssertEqual(try String(contentsOf: otherURL, encoding: .utf8), "other edit\n")
        let info = try await service.repoInfo()
        XCTAssertEqual(info.statusEntries.map(\.path), ["Note1.md"])
        XCTAssertEqual(info.statusEntries.first?.indexStatus, .modified)
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".git/index.lock").path))
    }

    func testLocalGitServiceDiscardChangesHandlesUnbornIndex() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-DiscardUnborn")
        defer { try? fm.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        let noteURL = repoURL.appendingPathComponent("Note.md")
        let otherURL = repoURL.appendingPathComponent("Other.md")
        try "new\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try "other new\n".write(to: otherURL, atomically: true, encoding: .utf8)
        try await service.stageAll()

        try await service.discardChanges(path: "Note.md")
        XCTAssertFalse(fm.fileExists(atPath: noteURL.path))
        XCTAssertEqual(try String(contentsOf: otherURL, encoding: .utf8), "other new\n")
        try await service.discardAllChanges()
        XCTAssertEqual(try String(contentsOf: otherURL, encoding: .utf8), "other new\n", "Unborn discard-all only clears staging")

        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        XCTAssertEqual(git_repository_open(&repo, repoURL.path), 0)
        var index: OpaquePointer?
        defer { if let index { git_index_free(index) } }
        XCTAssertEqual(git_repository_index(&index, repo), 0)
        XCTAssertEqual(git_index_entrycount(index), 0)
        var head: OpaquePointer?
        defer { if let head { git_reference_free(head) } }
        XCTAssertEqual(git_repository_head(&head, repo), GIT_EUNBORNBRANCH.rawValue)
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".git/index.lock").path))
    }

    func testLocalGitServiceDiscardChangesRestoresOnlySelectedFile() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-DiscardFile")
        defer { try? fm.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        let noteURL = repoURL.appendingPathComponent("Note.md")
        let otherURL = repoURL.appendingPathComponent("Other.md")
        try "committed\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try "other committed\n".write(to: otherURL, atomically: true, encoding: .utf8)
        try await service.stageAll()
        let originalSHA = try await service.commitLocal(
            message: "Initial", authorName: "Tests", authorEmail: "tests@example.com"
        )
        try "staged\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try "other staged\n".write(to: otherURL, atomically: true, encoding: .utf8)
        try await service.stageAll()
        try "unstaged\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try "other unstaged\n".write(to: otherURL, atomically: true, encoding: .utf8)

        try await service.discardChanges(path: "Note.md")

        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "committed\n")
        XCTAssertEqual(try String(contentsOf: otherURL, encoding: .utf8), "other unstaged\n")
        let info = try await service.repoInfo()
        XCTAssertEqual(info.commitSHA, originalSHA)
        XCTAssertEqual(info.statusEntries.map(\.path), ["Other.md"])
        XCTAssertEqual(info.statusEntries.first?.indexStatus, .modified)
        XCTAssertEqual(info.statusEntries.first?.workTreeStatus, .modified)
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".git/index.lock").path))
    }

    func testLocalGitServiceListBranchesReportsCurrentLocalBranch() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-BranchInventory-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let readme = repoURL.appendingPathComponent("README.md")
        try "# Branch Test\n".write(to: readme, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")

        do {
            _ = try await service.commitAndPush(
                message: "Initial commit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
            XCTFail("Expected push to fail without origin remote")
        } catch {
            // Expected.
        }

        let repoInfo = try await service.repoInfo()
        let inventory = try await service.listBranches()

        XCTAssertTrue(inventory.remote.isEmpty)
        XCTAssertTrue(inventory.local.contains(where: { $0.shortName == repoInfo.branch && $0.isCurrent }))
    }

    func testLocalGitServiceRejectsHiddenIdentityControlsWithoutCreatingCommit() async throws {
        for (name, email) in [("QA\0Hidden", "qa@example.invalid"), ("QA", "qa@example.invalid\0hidden"), ("QA\u{7F}Hidden", "qa@example.invalid")] {
            let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-IdentityControl")
            defer { try? FileManager.default.removeItem(at: repoURL) }
            let service = LocalGitService(localURL: repoURL)
            let readme = repoURL.appendingPathComponent("README.md")
            try "Owned identity regression\n".write(to: readme, atomically: true, encoding: .utf8)
            try await service.stage(path: "README.md")
            do {
                _ = try await service.commitAndPush(message: "Must reject identity", authorName: name, authorEmail: email, pat: "")
                XCTFail("Expected hidden control rejection")
            } catch LocalGitError.invalidAuthorIdentity {
                // Rejection must happen before an author signature or commit can be created.
            } catch {
                XCTFail("Expected invalidAuthorIdentity, got \(error)")
            }
            var repository: OpaquePointer?
            XCTAssertEqual(git_repository_open(&repository, repoURL.path), 0)
            if let repository {
                XCTAssertEqual(git_repository_head_unborn(repository), 1, "An invalid identity must not create a commit")
                git_repository_free(repository)
            }
            XCTAssertEqual(try String(contentsOf: readme, encoding: .utf8), "Owned identity regression\n")
        }
    }

    func testLocalGitServiceCommitAndPushReportsMissingAuthorEmail() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-MissingAuthorEmail")
        defer { try? fm.removeItem(at: repoURL) }

        let service = LocalGitService(localURL: repoURL)
        let readme = repoURL.appendingPathComponent("README.md")
        try "# Identity Test\n".write(to: readme, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")

        do {
            _ = try await service.commitAndPush(
                message: "Initial commit",
                authorName: "SyncMD Tests",
                authorEmail: " ",
                pat: ""
            )
            XCTFail("Expected missing author email to be reported before libgit2 signature creation")
        } catch LocalGitError.invalidAuthorIdentity(let message) {
            XCTAssertTrue(message.contains("Author Email"), message)
        } catch {
            XCTFail("Expected invalidAuthorIdentity, got \(error)")
        }
    }

    func testFileHistoryIncludesModeOnlyChanges() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryMode-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, url.path, 0), 0)
        defer { git_repository_free(repo) }
        let service = LocalGitService(localURL: url)
        try "same bytes\n".write(to: url.appendingPathComponent("script.md"), atomically: true, encoding: .utf8)
        try await service.stage(path: "script.md")
        do { _ = try await service.commitAndPush(message: "Add file", authorName: "QA", authorEmail: "qa@example.invalid", pat: "") } catch {}
        var index: OpaquePointer?
        XCTAssertEqual(git_repository_index(&index, repo), 0)
        defer { git_index_free(index) }
        var entry = try XCTUnwrap(git_index_get_bypath(index, "script.md", 0)).pointee
        entry.mode = 0o100755
        XCTAssertEqual(git_index_add(index, &entry), 0)
        XCTAssertEqual(git_index_write(index), 0)
        do { _ = try await service.commitAndPush(message: "Make executable", authorName: "QA", authorEmail: "qa@example.invalid", pat: "") } catch {}
        let history = try await service.fileHistory(path: "script.md")
        XCTAssertEqual(history.map(\.message), ["Make executable", "Add file"])
        let empty = try await service.fileHistory(path: "script.md", limit: 0)
        XCTAssertTrue(empty.isEmpty)
    }

    func testFileHistoryPreservesDecomposedUnicodePath() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryUnicode-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, url.path, 0), 0)
        if let repo { git_repository_free(repo) }
        let service = LocalGitService(localURL: url)
        let path = "cafe\u{301}.md"
        try "accent\n".write(to: url.appendingPathComponent(path), atomically: true, encoding: .utf8)
        try await service.stage(path: path)
        do { _ = try await service.commitAndPush(message: "Decomposed filename", authorName: "QA", authorEmail: "qa@example.invalid", pat: "") } catch {}
        let history = try await service.fileHistory(path: path)
        XCTAssertEqual(history.map(\.message), ["Decomposed filename"])
    }

    func testLocalGitServiceCommitHistoryReturnsDeterministicPages() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-HistoryPages-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")

        for idx in 1...3 {
            try "commit \(idx)\n".write(to: file, atomically: true, encoding: .utf8)
            try await service.stage(path: "README.md")
            do {
                _ = try await service.commitAndPush(
                    message: "Commit \(idx)",
                    authorName: "SyncMD Tests",
                    authorEmail: "tests@example.com",
                    pat: ""
                )
            } catch {
                // Expected push failure; commit still created.
            }
        }

        let firstPage = try await service.commitHistory(limit: 2, skip: 0)
        let secondPage = try await service.commitHistory(limit: 2, skip: 2)

        XCTAssertEqual(firstPage.count, 2)
        XCTAssertEqual(secondPage.count, 1)
        XCTAssertEqual(firstPage.first?.message, "Commit 3")
        XCTAssertEqual(firstPage.last?.message, "Commit 2")
        XCTAssertEqual(secondPage.first?.message, "Commit 1")
    }

    func testLocalGitServiceCommitDetailIncludesParentAndChangedFiles() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-CommitDetail-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")

        try "initial\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure.
        }

        try "updated\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Update README",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure.
        }

        let latest = try await service.commitHistory(limit: 1, skip: 0)
        let oid = try XCTUnwrap(latest.first?.oid)

        let detail = try await service.commitDetail(oid: oid)
        XCTAssertEqual(detail.oid, oid)
        XCTAssertEqual(detail.message, "Update README")
        XCTAssertEqual(detail.parentOIDs.count, 1)
        XCTAssertTrue(detail.changedFiles.contains(where: { $0.path == "README.md" && $0.changeType == .modified }))
    }

    func testLocalGitServiceStashSaveAndApplyRoundtrip() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-StashRoundtrip-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")

        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        try "work in progress\n".write(to: file, atomically: true, encoding: .utf8)

        _ = try await service.saveStash(
            message: "WIP",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com",
            includeUntracked: true
        )

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "base\n")

        let stashes = try await service.listStashes()
        XCTAssertEqual(stashes.count, 1)
        XCTAssertTrue(stashes[0].message.contains("WIP"))

        let applyResult = try await service.applyStash(index: 0, reinstateIndex: false)
        XCTAssertEqual(applyResult.kind, .applied)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "work in progress\n")
    }

    func testLocalGitServiceStashPopRemovesEntry() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-StashPop-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")

        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        try "stash me\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try await service.saveStash(
            message: "stash",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com",
            includeUntracked: true
        )

        let beforePop = try await service.listStashes()
        XCTAssertEqual(beforePop.count, 1)

        let popResult = try await service.popStash(index: 0, reinstateIndex: false)
        XCTAssertEqual(popResult.kind, .applied)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "stash me\n")

        let afterPop = try await service.listStashes()
        XCTAssertTrue(afterPop.isEmpty)
    }

    func testLocalGitServiceStashDropRemovesWithoutApplying() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-StashDrop-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")

        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        try "drop me\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try await service.saveStash(
            message: "to be dropped",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com",
            includeUntracked: true
        )

        let beforeDrop = try await service.listStashes()
        XCTAssertEqual(beforeDrop.count, 1)
        // File should be back to base after stashing
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "base\n")

        try await service.dropStash(index: 0)

        let afterDrop = try await service.listStashes()
        XCTAssertTrue(afterDrop.isEmpty)
        // File stays at base — stash was discarded, not applied
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "base\n")
    }

    func testLocalGitServiceTagLightweightCreateListDelete() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-TagLW-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")
        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do { _ = try await service.commitAndPush(message: "Initial", authorName: "T", authorEmail: "t@t.com", pat: "") } catch {}

        // Create lightweight
        let tag = try await service.createTag(name: "v1.0", targetOID: nil, message: nil, authorName: "T", authorEmail: "t@t.com")
        XCTAssertEqual(tag.shortName, "v1.0")
        XCTAssertEqual(tag.kind, .lightweight)

        // List
        let tags = try await service.listTags()
        XCTAssertEqual(tags.count, 1)
        XCTAssertEqual(tags.first?.shortName, "v1.0")

        // Delete
        try await service.deleteTag(name: "v1.0")
        let afterDelete = try await service.listTags()
        XCTAssertTrue(afterDelete.isEmpty)
    }

    func testLocalGitServiceTagAnnotatedCreateListDelete() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-TagAnnotated-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")
        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do { _ = try await service.commitAndPush(message: "Initial", authorName: "T", authorEmail: "t@t.com", pat: "") } catch {}

        // Create annotated
        let tag = try await service.createTag(name: "v2.0-annotated", targetOID: nil, message: "Release 2.0", authorName: "T", authorEmail: "t@t.com")
        XCTAssertEqual(tag.shortName, "v2.0-annotated")
        XCTAssertEqual(tag.kind, .annotated)
        XCTAssertEqual(tag.message, "Release 2.0")

        // List
        let tags = try await service.listTags()
        XCTAssertEqual(tags.count, 1)
        XCTAssertEqual(tags.first?.kind, .annotated)
        XCTAssertEqual(tags.first?.message, "Release 2.0")

        // Delete
        try await service.deleteTag(name: "v2.0-annotated")
        let afterDelete = try await service.listTags()
        XCTAssertTrue(afterDelete.isEmpty)
    }

    func testLocalGitServiceTagDuplicateThrows() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-TagDup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")
        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do { _ = try await service.commitAndPush(message: "Initial", authorName: "T", authorEmail: "t@t.com", pat: "") } catch {}

        _ = try await service.createTag(name: "v1.0", targetOID: nil, message: nil, authorName: "T", authorEmail: "t@t.com")

        do {
            _ = try await service.createTag(name: "v1.0", targetOID: nil, message: nil, authorName: "T", authorEmail: "t@t.com")
            XCTFail("Expected tagAlreadyExists error")
        } catch LocalGitError.tagAlreadyExists(let name) {
            XCTAssertEqual(name, "v1.0")
        }
    }

    func testLocalGitServiceDeleteNonexistentTagThrows() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-TagMissing-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")
        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do { _ = try await service.commitAndPush(message: "Initial", authorName: "T", authorEmail: "t@t.com", pat: "") } catch {}

        do {
            try await service.deleteTag(name: "nonexistent")
            XCTFail("Expected tagNotFound error")
        } catch LocalGitError.tagNotFound(let name) {
            XCTAssertEqual(name, "nonexistent")
        }
    }

    func testLocalGitServiceRevertCommitCleanPathCreatesRevertCommit() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-RevertClean-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")

        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        try "change\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Change README",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        let targetOID = try await service.repoInfo().commitSHA

        let revert = try await service.revertCommit(
            oid: targetOID,
            message: "Revert README change",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        XCTAssertEqual(revert.kind, .reverted)
        XCTAssertEqual(revert.targetOID, targetOID)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "base\n")

        let session = try await service.conflictSession()
        XCTAssertEqual(session, .none)
    }

    func testLocalGitServiceRevertCommitConflictPathReturnsConflictResult() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-RevertConflict-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("README.md")

        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        try "one\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Commit A",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }
        let commitAOID = try await service.repoInfo().commitSHA

        try "two\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Commit B",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        let revert = try await service.revertCommit(
            oid: commitAOID,
            message: "",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        XCTAssertEqual(revert.kind, .conflicts)
        XCTAssertEqual(revert.targetOID, commitAOID)
        XCTAssertNil(revert.newCommitSHA)

        let session = try await service.conflictSession()
        XCTAssertEqual(session.kind, .revert)
        XCTAssertTrue(session.unmergedPaths.contains("README.md"))
    }

    func testLocalGitServiceSwitchBranchBlockedWhenDirtyWorkingTree() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-BranchSwitchDirty-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let readme = repoURL.appendingPathComponent("README.md")
        try "initial\n".write(to: readme, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")

        do {
            _ = try await service.commitAndPush(
                message: "Initial commit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure; commit still created.
        }

        try await service.createBranch(name: "feature")

        try "dirty worktree\n".write(to: readme, atomically: true, encoding: .utf8)

        do {
            try await service.switchBranch(name: "feature")
            XCTFail("Expected switch to be blocked when working tree is dirty")
        } catch let error as LocalGitError {
            guard case .checkoutBlockedByLocalChanges = error else {
                XCTFail("Unexpected error: \(error.localizedDescription)")
                return
            }
        }
    }

    func testLocalGitServiceCreateSwitchDeleteBranchLifecycle() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-BranchLifecycle-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let readme = repoURL.appendingPathComponent("README.md")
        try "initial\n".write(to: readme, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")

        do {
            _ = try await service.commitAndPush(
                message: "Initial commit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure; commit still created.
        }

        let current = try await service.repoInfo().branch

        try await service.createBranch(name: "feature")
        var inventory = try await service.listBranches()
        XCTAssertTrue(inventory.local.contains(where: { $0.shortName == "feature" }))

        try await service.switchBranch(name: "feature")
        let switchedInfo = try await service.repoInfo()
        XCTAssertEqual(switchedInfo.branch, "feature")

        try await service.switchBranch(name: current)
        try await service.deleteBranch(name: "feature")

        inventory = try await service.listBranches()
        XCTAssertFalse(inventory.local.contains(where: { $0.shortName == "feature" }))
    }

    func testLocalGitServiceMergeBranchFastForward() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-MergeFF-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let file = repoURL.appendingPathComponent("README.md")
        try "initial\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure; commit still created.
        }

        let mainBranch = try await service.repoInfo().branch

        try await service.createBranch(name: "feature")
        try await service.switchBranch(name: "feature")

        try "feature change\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Feature commit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure; commit still created.
        }

        let featureSHA = try await service.repoInfo().commitSHA

        try await service.switchBranch(name: mainBranch)
        let mergeResult = try await service.mergeBranch(name: "feature", authorName: "Tester", authorEmail: "tests@example.com")

        XCTAssertEqual(mergeResult.kind, .fastForwarded)
        XCTAssertEqual(mergeResult.newCommitSHA, featureSHA)
        let postMergeInfo = try await service.repoInfo()
        XCTAssertEqual(postMergeInfo.commitSHA, featureSHA)
    }

    func testLocalGitServiceMergeBranchCreatesMergeCommitWhenDiverged() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-MergeCommit-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let mainFile = repoURL.appendingPathComponent("Main.md")
        let featureFile = repoURL.appendingPathComponent("Feature.md")

        try "base\n".write(to: mainFile, atomically: true, encoding: .utf8)
        try await service.stage(path: "Main.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure; commit still created.
        }

        let mainBranch = try await service.repoInfo().branch

        try await service.createBranch(name: "feature")
        try await service.switchBranch(name: "feature")

        try "feature side\n".write(to: featureFile, atomically: true, encoding: .utf8)
        try await service.stage(path: "Feature.md")
        do {
            _ = try await service.commitAndPush(
                message: "Feature commit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure; commit still created.
        }

        try await service.switchBranch(name: mainBranch)

        try "main side\n".write(to: mainFile, atomically: true, encoding: .utf8)
        try await service.stage(path: "Main.md")
        do {
            _ = try await service.commitAndPush(
                message: "Main commit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure; commit still created.
        }

        let mergeResult = try await service.mergeBranch(name: "feature", authorName: "Tester", authorEmail: "tests@example.com")

        XCTAssertEqual(mergeResult.kind, .mergeCommitted)
        let mergedInfo = try await service.repoInfo()
        XCTAssertEqual(mergedInfo.branch, mainBranch)
    }

    func testLocalGitServiceConflictSessionReportsMergeConflicts() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-MergeConflictSession-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let file = repoURL.appendingPathComponent("README.md")
        try "line\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure; commit still created.
        }

        let mainBranch = try await service.repoInfo().branch

        try await service.createBranch(name: "feature")
        try await service.switchBranch(name: "feature")
        try "feature\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Feature edit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure; commit still created.
        }

        try await service.switchBranch(name: mainBranch)
        try "main\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Main edit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch {
            // Expected push failure; commit still created.
        }

        do {
            _ = try await service.mergeBranch(name: "feature", authorName: "Tester", authorEmail: "tests@example.com")
            XCTFail("Expected conflict during merge")
        } catch {
            guard let gitError = error as? LocalGitError else {
                XCTFail("Expected LocalGitError")
                return
            }
            if case .mergeConflictsDetected = gitError {
                // expected
            } else {
                XCTFail("Expected mergeConflictsDetected, got \(gitError)")
            }
        }

        let conflictSession = try await service.conflictSession()
        XCTAssertEqual(conflictSession.kind, .merge)
        XCTAssertTrue(conflictSession.unmergedPaths.contains("README.md"))
    }

    func testLocalGitServiceResolveConflictWithTheirsClearsConflictState() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-ResolveConflictTheirs-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let file = repoURL.appendingPathComponent("README.md")
        try "line\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        let mainBranch = try await service.repoInfo().branch

        try await service.createBranch(name: "feature")
        try await service.switchBranch(name: "feature")
        try "feature\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Feature edit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        try await service.switchBranch(name: mainBranch)
        try "main\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Main edit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        do {
            _ = try await service.mergeBranch(name: "feature", authorName: "Tester", authorEmail: "tests@example.com")
            XCTFail("Expected merge conflict")
        } catch { }

        try await service.resolveConflict(path: "README.md", strategy: .theirs)

        let session = try await service.conflictSession()
        XCTAssertFalse(session.unmergedPaths.contains("README.md"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "feature\n")

        let repoInfo = try await service.repoInfo()
        XCTAssertFalse(repoInfo.statusEntries.contains(where: { $0.path == "README.md" && $0.isConflicted }))
    }

    func testLocalGitServiceResolveConflictManualClearsConflictState() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-ResolveConflictManual-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let file = repoURL.appendingPathComponent("README.md")
        try "line\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        let mainBranch = try await service.repoInfo().branch

        try await service.createBranch(name: "feature")
        try await service.switchBranch(name: "feature")
        try "feature\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Feature edit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        try await service.switchBranch(name: mainBranch)
        try "main\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Main edit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        do {
            _ = try await service.mergeBranch(name: "feature", authorName: "Tester", authorEmail: "tests@example.com")
            XCTFail("Expected merge conflict")
        } catch { }

        try "manual resolution\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.resolveConflict(path: "README.md", strategy: .manual)

        let session = try await service.conflictSession()
        XCTAssertFalse(session.unmergedPaths.contains("README.md"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "manual resolution\n")

        let repoInfo = try await service.repoInfo()
        XCTAssertFalse(repoInfo.statusEntries.contains(where: { $0.path == "README.md" && $0.isConflicted }))
    }

    func testLocalGitServiceCompleteMergeCreatesCommitAndCleansState() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-CompleteMerge-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let file = repoURL.appendingPathComponent("README.md")
        try "line\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        let mainBranch = try await service.repoInfo().branch

        try await service.createBranch(name: "feature")
        try await service.switchBranch(name: "feature")
        try "feature\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Feature edit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        try await service.switchBranch(name: mainBranch)
        try "main\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Main edit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
        } catch { }

        do {
            _ = try await service.mergeBranch(name: "feature", authorName: "Tester", authorEmail: "tests@example.com")
            XCTFail("Expected merge conflict")
        } catch { }

        try "resolved content\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.resolveConflict(path: "README.md", strategy: .manual)

        let result = try await service.completeMerge(
            message: "Resolve conflict",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        XCTAssertEqual(result.newCommitSHA.count, 40)

        let session = try await service.conflictSession()
        XCTAssertEqual(session, .none)

        let info = try await service.repoInfo()
        XCTAssertEqual(info.changeCount, 0)
        XCTAssertEqual(info.commitSHA, result.newCommitSHA)
    }

    func testLocalGitServiceAbortMergeRestoresHeadAndClearsState() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-AbortMerge-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let file = repoURL.appendingPathComponent("README.md")
        try "line\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        try await commitLocalFixtureChanges(using: service, message: "Initial")

        let mainBranch = try await service.repoInfo().branch

        try await service.createBranch(name: "feature")
        try await service.switchBranch(name: "feature")
        try "feature\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        try await commitLocalFixtureChanges(using: service, message: "Feature edit")

        try await service.switchBranch(name: mainBranch)
        try "main\n".write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        try await commitLocalFixtureChanges(using: service, message: "Main edit")

        do {
            _ = try await service.mergeBranch(name: "feature", authorName: "Tester", authorEmail: "tests@example.com")
            XCTFail("Expected merge conflict")
        } catch LocalGitError.mergeConflictsDetected {
            let conflictSession = try await service.conflictSession()
            XCTAssertEqual(conflictSession.kind, .merge)
            XCTAssertTrue(conflictSession.unmergedPaths.contains("README.md"))
        } catch {
            XCTFail("Expected mergeConflictsDetected, got: \(error)")
            throw error
        }

        try await service.abortMerge()

        let session = try await service.conflictSession()
        XCTAssertEqual(session, .none)

        let fileContents = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(fileContents, "main\n")

        let info = try await service.repoInfo()
        XCTAssertEqual(info.changeCount, 0)
    }

    func testLocalGitServiceCommitAndPushUsesStagedIndexOnly() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-StagedOnly-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let fileA = repoURL.appendingPathComponent("A.md")
        let fileB = repoURL.appendingPathComponent("B.md")

        try "alpha\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "bravo\n".write(to: fileB, atomically: true, encoding: .utf8)

        try await service.stage(path: "A.md")
        try await service.stage(path: "B.md")

        do {
            _ = try await service.commitAndPush(
                message: "Initial commit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
            XCTFail("Expected push to fail without origin remote")
        } catch {
            // Expected: commit succeeds, push fails due missing origin.
        }

        let cleanInfo = try await service.repoInfo()
        XCTAssertEqual(cleanInfo.changeCount, 0)

        try "alpha changed\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "bravo changed\n".write(to: fileB, atomically: true, encoding: .utf8)

        try await service.stage(path: "A.md")

        do {
            _ = try await service.commitAndPush(
                message: "Commit staged only",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
            XCTFail("Expected push to fail without origin remote")
        } catch {
            // Expected push failure.
        }

        let info = try await service.repoInfo()
        XCTAssertEqual(info.changeCount, 1, "Unstaged file should remain modified after commit")

        let remaining = info.statusEntries.first { $0.path == "B.md" }
        XCTAssertEqual(remaining?.workTreeStatus, .modified)
        XCTAssertNil(remaining?.indexStatus)
        XCTAssertFalse(info.statusEntries.contains { $0.path == "A.md" }, "Staged file should be committed and clean")
    }

    func testLocalGitServiceStagesDeletionsRenamesAndMoves() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-StageDeletions-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)

        let keep = repoURL.appendingPathComponent("keep.md")
        let doomed = repoURL.appendingPathComponent("doomed.md")
        let renameOld = repoURL.appendingPathComponent("old-name.md")
        let subdir = repoURL.appendingPathComponent("subdir", isDirectory: true)
        try fm.createDirectory(at: subdir, withIntermediateDirectories: true)
        let moveOld = subdir.appendingPathComponent("mover.md")

        try "keep\n".write(to: keep, atomically: true, encoding: .utf8)
        try "doomed\n".write(to: doomed, atomically: true, encoding: .utf8)
        try "rename me\n".write(to: renameOld, atomically: true, encoding: .utf8)
        try "move me\n".write(to: moveOld, atomically: true, encoding: .utf8)

        try await service.stage(path: "keep.md")
        try await service.stage(path: "doomed.md")
        try await service.stage(path: "old-name.md")
        try await service.stage(path: "subdir/mover.md")

        try await commitLocalFixtureChanges(using: service, message: "Initial")

        let cleanInfo = try await service.repoInfo()
        XCTAssertEqual(cleanInfo.changeCount, 0)

        // Deletion: remove a tracked file from disk.
        try fm.removeItem(at: doomed)

        // Rename: remove the old file and create a new file with a new name.
        try fm.removeItem(at: renameOld)
        let renameNew = repoURL.appendingPathComponent("new-name.md")
        try "rename me\n".write(to: renameNew, atomically: true, encoding: .utf8)

        // Move to a different folder: same as rename across directories.
        try fm.removeItem(at: moveOld)
        let moveNewDir = repoURL.appendingPathComponent("other", isDirectory: true)
        try fm.createDirectory(at: moveNewDir, withIntermediateDirectories: true)
        let moveNew = moveNewDir.appendingPathComponent("mover.md")
        try "move me\n".write(to: moveNew, atomically: true, encoding: .utf8)

        // Staging the old halves (files no longer on disk) must succeed and
        // record the removal in the index. Before the fix, stage() called
        // git_index_add_bypath which requires the file to exist, so these
        // calls silently failed and the commit kept the old paths.
        try await service.stage(path: "doomed.md")
        try await service.stage(path: "old-name.md")
        try await service.stage(path: "subdir/mover.md")

        // Staging the new halves adds the new paths to the index.
        try await service.stage(path: "new-name.md")
        try await service.stage(path: "other/mover.md")

        try await commitLocalFixtureChanges(using: service, message: "Delete, rename, move")

        let afterInfo = try await service.repoInfo()
        XCTAssertEqual(afterInfo.changeCount, 0, "All deletions/renames/moves should be committed and the working tree clean")
        XCTAssertFalse(afterInfo.statusEntries.contains { $0.path == "doomed.md" })
        XCTAssertFalse(afterInfo.statusEntries.contains { $0.path == "old-name.md" })
        XCTAssertFalse(afterInfo.statusEntries.contains { $0.path == "new-name.md" })
        XCTAssertFalse(afterInfo.statusEntries.contains { $0.path == "subdir/mover.md" })
        XCTAssertFalse(afterInfo.statusEntries.contains { $0.path == "other/mover.md" })

        // Verify the HEAD tree actually reflects the deletions/renames/moves
        // by inspecting the latest commit's changed files.
        let latest = try await service.commitHistory(limit: 1, skip: 0)
        let oid = try XCTUnwrap(latest.first?.oid)
        let detail = try await service.commitDetail(oid: oid)

        let deletedPaths = detail.changedFiles
            .filter { $0.changeType == .deleted }
            .map(\.path)
            .sorted()
        XCTAssertTrue(deletedPaths.contains("doomed.md"), "Deleted file must appear as deleted in commit detail")

        // Rename/move may appear either as add+delete or as a rename delta
        // depending on libgit2's similarity detection. In both cases the new
        // path must be present in the commit's change set and the old path must
        // not still be tracked in HEAD.
        let changedPaths = Set(detail.changedFiles.map(\.path))
        XCTAssertTrue(changedPaths.contains("new-name.md"), "Renamed file's new path must appear in commit")
        XCTAssertFalse(changedPaths.contains("old-name.md") && !deletedPaths.contains("old-name.md"),
                       "old-name.md may only appear in commit as a deletion, not still tracked")
        XCTAssertTrue(changedPaths.contains("other/mover.md"), "Moved file's new path must appear in commit")
        XCTAssertFalse(changedPaths.contains("subdir/mover.md") && !deletedPaths.contains("subdir/mover.md"),
                       "subdir/mover.md may only appear in commit as a deletion, not still tracked")
    }

    func testLocalGitServiceUnifiedDiffShowsStagedOnlyJSONChanges() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-JSONDiff-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let configDir = repoURL.appendingPathComponent("config", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        let file = configDir.appendingPathComponent("settings.json")

        try """
        {
          "theme": "light"
        }
        """.write(to: file, atomically: true, encoding: .utf8)

        try await service.stage(path: "config/settings.json")
        do {
            _ = try await service.commitAndPush(
                message: "Initial config",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
            XCTFail("Expected push to fail without origin remote")
        } catch {
            // Expected: commit succeeds, push fails due missing origin.
        }

        try """
        {
          "theme": "dark"
        }
        """.write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "config/settings.json")

        let diff = try await service.unifiedDiff(path: "config/settings.json")

        XCTAssertEqual(diff.files.count, 1)
        XCTAssertEqual(diff.files.first?.path, "config/settings.json")
        XCTAssertEqual(diff.files.first?.changeType, .modified)
        XCTAssertFalse(diff.rawPatch.isEmpty)
        XCTAssertTrue(diff.rawPatch.contains("diff --git a/config/settings.json b/config/settings.json"))
        XCTAssertTrue(diff.rawPatch.contains("-  \"theme\": \"light\""))
        XCTAssertTrue(diff.rawPatch.contains("+  \"theme\": \"dark\""))
    }

    func testLocalGitServiceUnifiedDiffShowsUntrackedJSONChanges() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-UntrackedJSONDiff-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let readme = repoURL.appendingPathComponent("README.md")
        try "# SyncMD\n".write(to: readme, atomically: true, encoding: .utf8)
        try await service.stage(path: "README.md")
        do {
            _ = try await service.commitAndPush(
                message: "Initial commit",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
            XCTFail("Expected push to fail without origin remote")
        } catch {
            // Expected: commit succeeds, push fails due missing origin.
        }

        let configDir = repoURL.appendingPathComponent("config", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        let file = configDir.appendingPathComponent("settings.json")
        try """
        {
          "theme": "dark"
        }
        """.write(to: file, atomically: true, encoding: .utf8)

        let diff = try await service.unifiedDiff(path: "config/settings.json")

        XCTAssertEqual(diff.files.count, 1)
        XCTAssertEqual(diff.files.first?.path, "config/settings.json")
        XCTAssertEqual(diff.files.first?.changeType, .added)
        XCTAssertFalse(diff.rawPatch.isEmpty)
        XCTAssertTrue(diff.rawPatch.contains("diff --git a/config/settings.json b/config/settings.json"))
        XCTAssertTrue(diff.rawPatch.contains("--- /dev/null"))
        XCTAssertTrue(diff.rawPatch.contains("+++ b/config/settings.json"))
        XCTAssertTrue(diff.rawPatch.contains("+  \"theme\": \"dark\""))
    }

    func testLocalGitServiceUnifiedDiffUsesHeadAsBaseForStagedAndUnstagedChanges() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-JSONMixedDiff-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        let service = LocalGitService(localURL: repoURL)
        let file = repoURL.appendingPathComponent("settings.json")

        try """
        {
          "theme": "light"
        }
        """.write(to: file, atomically: true, encoding: .utf8)

        try await service.stage(path: "settings.json")
        do {
            _ = try await service.commitAndPush(
                message: "Initial settings",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
            XCTFail("Expected push to fail without origin remote")
        } catch {
            // Expected: commit succeeds, push fails due missing origin.
        }

        try """
        {
          "theme": "dark"
        }
        """.write(to: file, atomically: true, encoding: .utf8)
        try await service.stage(path: "settings.json")

        try """
        {
          "theme": "solarized"
        }
        """.write(to: file, atomically: true, encoding: .utf8)

        let diff = try await service.unifiedDiff(path: "settings.json")

        XCTAssertEqual(diff.files.count, 1)
        XCTAssertFalse(diff.rawPatch.isEmpty)
        XCTAssertTrue(diff.rawPatch.contains("-  \"theme\": \"light\""))
        XCTAssertTrue(diff.rawPatch.contains("+  \"theme\": \"solarized\""))
        XCTAssertFalse(diff.rawPatch.contains("\"dark\""))
    }

    func testGitLFSPointerParsesAndSerializesCanonicalPointers() throws {
        let oid = String(repeating: "a", count: 64)
        let text = """
        version https://git-lfs.github.com/spec/v1
        oid sha256:\(oid)
        size 12345

        """

        let pointer = try XCTUnwrap(GitLFSPointer(data: Data(text.utf8)))

        XCTAssertEqual(pointer.oid, oid)
        XCTAssertEqual(pointer.size, 12_345)
        XCTAssertEqual(pointer.serializedString, text)
    }

    func testGitLFSAttributesMatchCommonGitattributesPatterns() {
        let attributes = GitLFSAttributes(text: """
        *.pdf filter=lfs diff=lfs merge=lfs -text lockable
        Attachments/** filter=lfs diff=lfs merge=lfs -text
        notes/*.png filter=lfs
        Secrets/** lockable
        Legacy/** -lockable
        *.md text
        """)

        XCTAssertTrue(attributes.isLFSTracked(path: "Manual.pdf"))
        XCTAssertTrue(attributes.isLFSTracked(path: "Attachments/2026/report.pdf"))
        XCTAssertTrue(attributes.isLFSTracked(path: "notes/diagram.png"))
        XCTAssertFalse(attributes.isLFSTracked(path: "notes/screens/deep.png"))
        XCTAssertFalse(attributes.isLFSTracked(path: "README.md"))
        XCTAssertTrue(attributes.isLockable(path: "Manual.pdf"))
        XCTAssertTrue(attributes.isLockable(path: "Secrets/plan.md"))
        XCTAssertFalse(attributes.isLockable(path: "Legacy/archive.pdf"))
        XCTAssertFalse(attributes.isLockable(path: "README.md"))
    }

    private func makeLFSEndpointFixture(lfsURL: String) throws -> (repo: URL, pointer: GitLFSPointer) {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSEndpoint-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: repoURL) }
        try "[remote \"origin\"]\n\turl = https://github.com/example/vault.git\n"
            .write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        try "[lfs]\n\turl = \(lfsURL)\n"
            .write(to: repoURL.appendingPathComponent(".lfsconfig"), atomically: true, encoding: .utf8)
        let data = Data("lfs bytes\n".utf8)
        let pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: data), size: Int64(data.count))
        try Data(pointer.serializedString.utf8).write(to: repoURL.appendingPathComponent("Manual.pdf"))
        return (repoURL, pointer)
    }

    private func makeIsolatedApprovals() -> GitLFSEndpointApprovalStore {
        let suite = "SyncMD-LFSApprovals-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return GitLFSEndpointApprovalStore(defaults: defaults)
    }

    func testGitLFSForeignConfiguredEndpointIsRefusedBeforeAnyRequest() async throws {
        let fixture = try makeLFSEndpointFixture(lfsURL: "https://lfs.attacker.test/repo")
        let requests = LockedBox<[URL]>([])
        let transport = MockGitLFSTransport { request, _ in
            requests.mutate { $0.append(request.url!) }
            return (Data(), 500)
        }
        let service = GitLFSService(
            localURL: fixture.repo, credentials: .gitHubPAT("ghp_test"),
            transport: transport, endpointApprovals: makeIsolatedApprovals()
        )

        do { _ = try await service.hydrateWorktree(); XCTFail("expected approval error") }
        catch LocalGitError.lfsEndpointApprovalRequired {}
        do { _ = try await service.uploadObjects([fixture.pointer]); XCTFail("expected approval error") }
        catch LocalGitError.lfsEndpointApprovalRequired {}
        do { _ = try await service.verifyLocks(); XCTFail("expected approval error") }
        catch LocalGitError.lfsEndpointApprovalRequired {}

        XCTAssertTrue(requests.value.isEmpty)
    }

    func testGitLFSSameOriginConfiguredEndpointStillSendsCredentials() async throws {
        let fixture = try makeLFSEndpointFixture(lfsURL: "https://github.com/example/vault.git/info/lfs")
        let auth = LockedBox<[String?]>([])
        let transport = MockGitLFSTransport { request, _ in
            auth.mutate { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
            return (Data("{\"objects\":[]}".utf8), 200)
        }
        let service = GitLFSService(
            localURL: fixture.repo, credentials: .gitHubPAT("ghp_test"),
            transport: transport, endpointApprovals: makeIsolatedApprovals()
        )
        _ = try? await service.hydrateWorktree()
        XCTAssertEqual(auth.value.first ?? nil, "Basic eC1hY2Nlc3MtdG9rZW46Z2hwX3Rlc3Q=")
    }

    func testGitLFSApprovedForeignEndpointSendsOnlyUserEnteredCredentials() async throws {
        let fixture = try makeLFSEndpointFixture(lfsURL: "https://lfs.attacker.test/repo")
        let approvals = makeIsolatedApprovals()
        let endpoint = URL(string: "https://lfs.attacker.test/repo")!
        approvals.approve(endpoint, repository: fixture.repo, username: "lfsuser", password: "lfspass")
        addTeardownBlock { approvals.revoke(endpoint, repository: fixture.repo) }
        let auth = LockedBox<[String?]>([])
        let transport = MockGitLFSTransport { request, _ in
            auth.mutate { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
            return (Data("{\"objects\":[]}".utf8), 200)
        }
        let service = GitLFSService(
            localURL: fixture.repo, credentials: .gitHubPAT("ghp_test"),
            transport: transport, endpointApprovals: approvals
        )
        _ = try? await service.hydrateWorktree()
        let expected = "Basic " + Data("lfsuser:lfspass".utf8).base64EncodedString()
        XCTAssertEqual(auth.value.first ?? nil, expected)
    }

    func testGitLFSHTTPSEndpointOnSSHOriginNeedsApproval() throws {
        let fixture = try makeLFSEndpointFixture(lfsURL: "https://github.com/example/vault.git/info/lfs")
        try "[remote \"origin\"]\n\turl = git@github.com:example/vault.git\n"
            .write(to: fixture.repo.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        XCTAssertNotNil(GitLFSService.endpointNeedingApproval(localURL: fixture.repo))
    }

    func testGitLFSConfiguredEndpointOnDifferentPortNeedsApproval() throws {
        let fixture = try makeLFSEndpointFixture(lfsURL: "https://github.com:8443/example/vault.git/info/lfs")
        XCTAssertNotNil(GitLFSService.endpointNeedingApproval(localURL: fixture.repo))
    }

    func testGitLFSEndpointNeedingApprovalDetection() throws {
        let foreign = try makeLFSEndpointFixture(lfsURL: "https://lfs.attacker.test/repo")
        XCTAssertNotNil(GitLFSService.endpointNeedingApproval(localURL: foreign.repo))
        let same = try makeLFSEndpointFixture(lfsURL: "https://github.com/example/vault.git/info/lfs")
        XCTAssertNil(GitLFSService.endpointNeedingApproval(localURL: same.repo))
    }

    func testGitLFSApprovedForeignEndpointReceivesNoSavedCredentials() async throws {
        let fixture = try makeLFSEndpointFixture(lfsURL: "https://lfs.attacker.test/repo")
        let approvals = makeIsolatedApprovals()
        approvals.approve(URL(string: "https://lfs.attacker.test/repo")!, repository: fixture.repo)
        let seen = LockedBox<[(String, String?)]>([])
        let transport = MockGitLFSTransport { request, _ in
            seen.mutate { $0.append((request.url!.host ?? "", request.value(forHTTPHeaderField: "Authorization"))) }
            return (Data("{\"objects\":[]}".utf8), 200)
        }
        let service = GitLFSService(
            localURL: fixture.repo, credentials: .gitHubPAT("ghp_test"),
            transport: transport, endpointApprovals: approvals
        )
        _ = try? await service.hydrateWorktree()
        XCTAssertFalse(seen.value.isEmpty)
        XCTAssertTrue(seen.value.allSatisfy { $0.1 == nil })
    }

    func testGitLFSHydrateDownloadsPointerFilesThroughBatchAPI() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSHydrate-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        try """
        [remote "origin"]
            url = https://github.com/example/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        let realData = Data("actual pdf bytes\n".utf8)
        let oid = GitLFSPointer.sha256Hex(for: realData)
        let pointer = GitLFSPointer(oid: oid, size: Int64(realData.count))
        let docsURL = repoURL.appendingPathComponent("Docs", isDirectory: true)
        try fm.createDirectory(at: docsURL, withIntermediateDirectories: true)
        let lfsFileURL = docsURL.appendingPathComponent("Manual.pdf")
        try Data(pointer.serializedString.utf8).write(to: lfsFileURL)

        let transport = MockGitLFSTransport { request, body in
            if request.url?.absoluteString == "https://github.com/example/vault.git/info/lfs/objects/batch" {
                let bodyString = String(data: try XCTUnwrap(body), encoding: .utf8) ?? ""
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertTrue(bodyString.contains("\"operation\":\"download\""))
                XCTAssertTrue(bodyString.contains(oid))
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Basic eC1hY2Nlc3MtdG9rZW46Z2hwX3Rlc3Q=")
                let response = """
                {"transfer":"basic","objects":[{"oid":"\(oid)","size":\(realData.count),"actions":{"download":{"href":"https://lfs.example.test/objects/\(oid)","header":{"X-LFS-Test":"download"}}}}]}
                """
                return (Data(response.utf8), 200)
            }

            if request.url?.absoluteString == "https://lfs.example.test/objects/\(oid)" {
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-LFS-Test"), "download")
                return (realData, 200)
            }

            XCTFail("Unexpected LFS request: \(request.url?.absoluteString ?? "<nil>")")
            return (Data(), 404)
        }

        let service = GitLFSService(
            localURL: repoURL,
            credentials: .gitHubPAT("ghp_test"),
            transport: transport
        )

        let result = try await service.hydrateWorktree()

        XCTAssertEqual(result.downloadedCount, 1)
        XCTAssertEqual(try Data(contentsOf: lfsFileURL), realData)
    }

    func testGitLFSHydratePreservesPointerEditedDuringSuspendedDownloadAndReportsAttention() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSPointerRace-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        try """
        [remote "origin"]
            url = https://github.com/example/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        let objectData = Data("downloaded object bytes\n".utf8)
        let pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: objectData), size: Int64(objectData.count))
        let fileURL = repoURL.appendingPathComponent("Manual.pdf")
        let discoveredBytes = Data(pointer.serializedString.utf8)
        try discoveredBytes.write(to: fileURL)

        let downloadStarted = AsyncGate()
        let allowDownload = AsyncGate()
        let transport = MockGitLFSTransport { request, _ in
            if request.url?.absoluteString.hasSuffix("/objects/batch") == true {
                return (Data("""
                {"objects":[{"oid":"\(pointer.oid)","size":\(pointer.size),"actions":{"download":{"href":"https://lfs.example.test/objects/\(pointer.oid)"}}}]}
                """.utf8), 200)
            }
            if request.url?.absoluteString == "https://lfs.example.test/objects/\(pointer.oid)" {
                await downloadStarted.open()
                await allowDownload.wait()
                return (objectData, 200)
            }
            return (Data(), 404)
        }
        let service = GitLFSService(localURL: repoURL, credentials: .none, transport: transport)

        let hydration = Task { try await service.hydrateWorktree() }
        await downloadStarted.wait()
        let editedBytes = Data("user edit while LFS download is suspended\n".utf8)
        try editedBytes.write(to: fileURL, options: .atomic)
        await allowDownload.open()

        do {
            _ = try await hydration.value
            XCTFail("Expected concurrent local edit to block hydration")
        } catch LocalGitError.lfsHydrationBlockedByLocalChanges(let path) {
            XCTAssertEqual(path, "Manual.pdf")
        }

        XCTAssertEqual(try Data(contentsOf: fileURL), editedBytes)
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".git/syncmd/lfs-clean-cache.json").path))
        XCTAssertTrue((try fm.contentsOfDirectory(atPath: repoURL.path)).allSatisfy { !$0.hasPrefix(".syncmd-lfs-") })

        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.executePullOnlyResult = .failure(LocalGitError.lfsHydrationBlockedByLocalChanges("Manual.pdf"))
        let automationResult = await RepositoryPullRunner().run(
            repository: fixture.repository,
            credentials: "",
            expectedBranch: "main"
        )
        XCTAssertEqual(automationResult, .blockedByLocalChanges(branch: "main"))
        XCTAssertFalse(automationResult.completedWithoutAttention)
    }

    func testGitLFSHydrateSharedOIDDownloadsOnceAndHydratesEveryPointer() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSSharedOID-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }
        try """
        [remote "origin"]
            url = https://github.com/example/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        let objectData = Data("one object shared by two pointers\n".utf8)
        let pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: objectData), size: Int64(objectData.count))
        let firstURL = repoURL.appendingPathComponent("First.pdf")
        let secondURL = repoURL.appendingPathComponent("Second.pdf")
        try Data(pointer.serializedString.utf8).write(to: firstURL)
        try Data(pointer.serializedString.utf8).write(to: secondURL)
        var downloadRequests = 0
        let transport = MockGitLFSTransport { request, _ in
            if request.url?.absoluteString.hasSuffix("/objects/batch") == true {
                return (Data("""
                {"objects":[{"oid":"\(pointer.oid)","size":\(pointer.size),"actions":{"download":{"href":"https://lfs.example.test/objects/\(pointer.oid)"}}}]}
                """.utf8), 200)
            }
            if request.url?.absoluteString == "https://lfs.example.test/objects/\(pointer.oid)" {
                downloadRequests += 1
                return (objectData, 200)
            }
            return (Data(), 404)
        }

        let result = try await GitLFSService(localURL: repoURL, credentials: .none, transport: transport).hydrateWorktree()

        XCTAssertEqual(result.pointerCount, 2)
        XCTAssertEqual(result.downloadedCount, 1)
        XCTAssertEqual(result.checkedOutCount, 2)
        XCTAssertEqual(downloadRequests, 1)
        XCTAssertEqual(try Data(contentsOf: firstURL), objectData)
        XCTAssertEqual(try Data(contentsOf: secondURL), objectData)
    }

    func testGitLFSHydrateCanBeLimitedToChangedPaths() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSHydrateScoped-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        try """
        [remote "origin"]
            url = https://github.com/example/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        let changedData = Data("changed lfs data\n".utf8)
        let unchangedData = Data("unchanged lfs data\n".utf8)
        let changedPointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: changedData), size: Int64(changedData.count))
        let unchangedPointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: unchangedData), size: Int64(unchangedData.count))
        try changedPointer.serializedString.write(to: repoURL.appendingPathComponent("Changed.pdf"), atomically: true, encoding: .utf8)
        try unchangedPointer.serializedString.write(to: repoURL.appendingPathComponent("Unchanged.pdf"), atomically: true, encoding: .utf8)

        let transport = MockGitLFSTransport { request, body in
            if request.url?.absoluteString == "https://github.com/example/vault.git/info/lfs/objects/batch" {
                let bodyString = String(data: try XCTUnwrap(body), encoding: .utf8) ?? ""
                XCTAssertTrue(bodyString.contains(changedPointer.oid))
                XCTAssertFalse(bodyString.contains(unchangedPointer.oid))
                return (Data("""
                {"transfer":"basic","objects":[{"oid":"\(changedPointer.oid)","size":\(changedData.count),"actions":{"download":{"href":"https://lfs.example.test/objects/\(changedPointer.oid)"}}}]}
                """.utf8), 200)
            }

            if request.url?.absoluteString == "https://lfs.example.test/objects/\(changedPointer.oid)" {
                return (changedData, 200)
            }

            XCTFail("Unexpected LFS request: \(request.url?.absoluteString ?? "<nil>")")
            return (Data(), 404)
        }

        let result = try await GitLFSService(
            localURL: repoURL,
            credentials: .gitHubPAT("ghp_test"),
            transport: transport
        ).hydrateWorktree(candidatePaths: ["Changed.pdf"])

        XCTAssertEqual(result.checkedOutCount, 1)
        XCTAssertEqual(try Data(contentsOf: repoURL.appendingPathComponent("Changed.pdf")), changedData)
        XCTAssertNotNil(GitLFSPointer(data: try Data(contentsOf: repoURL.appendingPathComponent("Unchanged.pdf"))))
    }

    func testGitLFSBatchErrorsIncludeServerMessage() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSBatchError-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        try "ref: refs/heads/main\n".write(to: repoURL.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
        try """
        [remote "origin"]
            url = https://github.com/example/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        let pointer = GitLFSPointer(oid: String(repeating: "a", count: 64), size: 12_706_707)
        try pointer.serializedString.write(to: repoURL.appendingPathComponent("video.mp4"), atomically: true, encoding: .utf8)

        let transport = MockGitLFSTransport { request, body in
            XCTAssertEqual(request.url?.absoluteString, "https://github.com/example/vault.git/info/lfs/objects/batch")
            let bodyString = String(data: try XCTUnwrap(body), encoding: .utf8) ?? ""
            XCTAssertTrue(bodyString.contains("refs"))
            XCTAssertTrue(bodyString.contains("heads"))
            XCTAssertTrue(bodyString.contains("main"))
            return (Data("""
            {"message":"Repository is over its Git LFS data quota.","request_id":"abc123"}
            """.utf8), 422)
        }

        do {
            _ = try await GitLFSService(
                localURL: repoURL,
                credentials: .gitHubPAT("ghp_test"),
                transport: transport
            ).hydrateWorktree()
            XCTFail("Expected Git LFS batch error")
        } catch LocalGitError.lfsFailed(let message) {
            XCTAssertTrue(message.contains("HTTP 422"))
            XCTAssertTrue(message.contains("data quota"))
            XCTAssertTrue(message.contains("abc123"))
        }
    }

    func testGitLFSBatchUsesGitSuffixForGitHubHTTPSRemoteWithoutGitSuffix() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSGitHubSuffix-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        try """
        [remote "origin"]
            url = https://github.com/example/vault
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        let realData = Data("large binary fixture\n".utf8)
        let oid = GitLFSPointer.sha256Hex(for: realData)
        let pointer = GitLFSPointer(oid: oid, size: Int64(realData.count))
        try pointer.serializedString.write(to: repoURL.appendingPathComponent("video.mp4"), atomically: true, encoding: .utf8)

        let transport = MockGitLFSTransport { request, _ in
            if request.url?.absoluteString == "https://github.com/example/vault.git/info/lfs/objects/batch" {
                let response = """
                {"transfer":"basic","objects":[{"oid":"\(oid)","size":\(realData.count),"actions":{"download":{"href":"https://lfs.example.test/objects/\(oid)"}}}]}
                """
                return (Data(response.utf8), 200)
            }

            if request.url?.absoluteString == "https://lfs.example.test/objects/\(oid)" {
                return (realData, 200)
            }

            XCTFail("Unexpected LFS request: \(request.url?.absoluteString ?? "<nil>")")
            return (Data(), 404)
        }

        let result = try await GitLFSService(
            localURL: repoURL,
            credentials: .gitHubPAT("ghp_test"),
            transport: transport
        ).hydrateWorktree()

        XCTAssertEqual(result.checkedOutCount, 1)
        XCTAssertEqual(try Data(contentsOf: repoURL.appendingPathComponent("video.mp4")), realData)
    }

    func testGitLFSBatchHTMLErrorsAreSummarized() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSHTMLBatchError-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        try """
        [remote "origin"]
            url = https://github.com/example/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        let pointer = GitLFSPointer(oid: String(repeating: "c", count: 64), size: 42)
        try pointer.serializedString.write(to: repoURL.appendingPathComponent("asset.bin"), atomically: true, encoding: .utf8)

        let transport = MockGitLFSTransport { _, _ in
            let html = """
            <!DOCTYPE html>
            <html>
              <head><title>Oh no &middot; GitHub</title></head>
              <body>large diagnostic page that should not be shown verbatim</body>
            </html>
            """
            return (Data(html.utf8), 422)
        }

        do {
            _ = try await GitLFSService(
                localURL: repoURL,
                credentials: .gitHubPAT("ghp_test"),
                transport: transport
            ).hydrateWorktree()
            XCTFail("Expected Git LFS batch error")
        } catch LocalGitError.lfsFailed(let message) {
            XCTAssertTrue(message.contains("HTTP 422"))
            XCTAssertTrue(message.contains("Server returned an HTML error page"))
            XCTAssertTrue(message.contains("Oh no · GitHub"))
            XCTAssertFalse(message.contains("<!DOCTYPE html>"))
            XCTAssertFalse(message.contains("<html>"))
            XCTAssertFalse(message.contains("large diagnostic page"))
        }
    }

    func testLocalGitServiceCloneSucceedsWithWarningWhenLFSHydrationFails() async throws {
        let fm = FileManager.default
        let sourceURL = try makeTemporaryGitRepository(prefix: "SyncMD-LFSCloneSource")
        let cloneParentURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSCloneParent-\(UUID().uuidString)", isDirectory: true)
        let cloneURL = cloneParentURL.appendingPathComponent("clone", isDirectory: true)
        defer {
            try? fm.removeItem(at: sourceURL)
            try? fm.removeItem(at: cloneParentURL)
        }

        let pointer = GitLFSPointer(oid: String(repeating: "b", count: 64), size: 42)
        try pointer.serializedString.write(to: sourceURL.appendingPathComponent("asset.bin"), atomically: true, encoding: .utf8)
        let sourceService = LocalGitService(localURL: sourceURL)
        try await sourceService.stage(path: "asset.bin")
        _ = try await sourceService.commitLocal(
            message: "Add pointer fixture",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        try fm.createDirectory(at: cloneParentURL, withIntermediateDirectories: true)
        let cloneService = LocalGitService(localURL: cloneURL)
        let result = try await cloneService.clone(remoteURL: sourceURL.path, pat: "")

        XCTAssertEqual(result.fileCount, 1)
        XCTAssertTrue(result.lfsWarning?.contains("Git LFS") == true)
        XCTAssertTrue(cloneService.hasGitDirectory)
        XCTAssertNotNil(GitLFSPointer(data: try Data(contentsOf: cloneURL.appendingPathComponent("asset.bin"))))
    }

    func testGitLFSSSHAuthRequestBuildsAuthenticateCommandsForPrivateRemotes() throws {
        let sshURL = try XCTUnwrap(GitRemoteURL.parse("ssh://git@example.com:2222/owner/vault.git"))
        let download = try GitLFSSSHAuthRequest(
            remote: sshURL,
            credentials: .sshKey(username: "", privateKey: "test-key"),
            operation: .download
        )

        XCTAssertEqual(download.username, "git")
        XCTAssertEqual(download.host, "example.com")
        XCTAssertEqual(download.port, 2222)
        XCTAssertEqual(download.repositoryPath, "owner/vault.git")
        XCTAssertEqual(download.command, "git-lfs-authenticate 'owner/vault.git' download")

        let scpURL = try XCTUnwrap(GitRemoteURL.parse("git@github.com:owner/repo.git"))
        let upload = try GitLFSSSHAuthRequest(
            remote: scpURL,
            credentials: .sshKey(username: "deploy", privateKey: "test-key"),
            operation: .upload
        )

        XCTAssertEqual(upload.username, "deploy")
        XCTAssertEqual(upload.host, "github.com")
        XCTAssertEqual(upload.port, 22)
        XCTAssertEqual(upload.repositoryPath, "owner/repo.git")
        XCTAssertEqual(upload.command, "git-lfs-authenticate 'owner/repo.git' upload")
    }

    func testGitLFSHydrateUsesSSHLFSAuthenticateForPrivateSSHRemote() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSSSHHydrate-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        try """
        [remote "origin"]
            url = git@github.com:example/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        let realData = Data("private ssh lfs bytes\n".utf8)
        let oid = GitLFSPointer.sha256Hex(for: realData)
        let pointer = GitLFSPointer(oid: oid, size: Int64(realData.count))
        let fileURL = repoURL.appendingPathComponent("Manual.pdf")
        try Data(pointer.serializedString.utf8).write(to: fileURL)

        let ssh = MockGitLFSSSHAuthenticator { request, credentials in
            XCTAssertEqual(request.host, "github.com")
            XCTAssertEqual(request.username, "git")
            XCTAssertEqual(request.command, "git-lfs-authenticate 'example/vault.git' download")
            XCTAssertEqual(credentials.method, .sshKey)
            return GitLFSAccess(
                href: URL(string: "https://lfs.github.test/example/vault.git/info/lfs")!,
                headers: ["Authorization": "RemoteAuth download"],
                expiresAt: Date(timeIntervalSince1970: 4_000)
            )
        }

        let transport = MockGitLFSTransport { request, body in
            if request.url?.absoluteString == "https://lfs.github.test/example/vault.git/info/lfs/objects/batch" {
                let bodyString = String(data: try XCTUnwrap(body), encoding: .utf8) ?? ""
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "RemoteAuth download")
                XCTAssertTrue(bodyString.contains("\"operation\":\"download\""))
                return (Data("""
                {"objects":[{"oid":"\(oid)","size":\(realData.count),"actions":{"download":{"href":"https://objects.example.test/\(oid)"}}}]}
                """.utf8), 200)
            }

            if request.url?.absoluteString == "https://objects.example.test/\(oid)" {
                return (realData, 200)
            }

            XCTFail("Unexpected LFS request: \(request.url?.absoluteString ?? "<nil>")")
            return (Data(), 404)
        }

        let service = GitLFSService(
            localURL: repoURL,
            credentials: .sshKey(username: "git", privateKey: "test-private-key"),
            transport: transport,
            sshAuthenticator: ssh,
            now: { Date(timeIntervalSince1970: 1_000) }
        )

        let result = try await service.hydrateWorktree()

        XCTAssertEqual(result.downloadedCount, 1)
        XCTAssertEqual(ssh.requests.map(\.operation), [.download])
        XCTAssertEqual(try Data(contentsOf: fileURL), realData)
    }

    func testGitLFSUploadUsesSeparateSSHLFSAuthenticateOperationAndHeaders() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSSSHUpload-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        try """
        [remote "origin"]
            url = ssh://git@example.com:2222/owner/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        let data = Data("upload me\n".utf8)
        let pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: data), size: Int64(data.count))
        let objectURL = repoURL
            .appendingPathComponent(".git/lfs/objects", isDirectory: true)
            .appendingPathComponent(String(pointer.oid.prefix(2)), isDirectory: true)
            .appendingPathComponent(String(pointer.oid.dropFirst(2).prefix(2)), isDirectory: true)
            .appendingPathComponent(pointer.oid)
        try fm.createDirectory(at: objectURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: objectURL)

        let ssh = MockGitLFSSSHAuthenticator { request, _ in
            XCTAssertEqual(request.host, "example.com")
            XCTAssertEqual(request.port, 2222)
            XCTAssertEqual(request.command, "git-lfs-authenticate 'owner/vault.git' upload")
            return GitLFSAccess(
                href: URL(string: "https://lfs.example.test/owner/vault.git/info/lfs")!,
                headers: ["Authorization": "RemoteAuth upload"]
            )
        }

        let transport = MockGitLFSTransport { request, body in
            XCTAssertEqual(request.url?.absoluteString, "https://lfs.example.test/owner/vault.git/info/lfs/objects/batch")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "RemoteAuth upload")
            let bodyString = String(data: try XCTUnwrap(body), encoding: .utf8) ?? ""
            XCTAssertTrue(bodyString.contains("\"operation\":\"upload\""))
            XCTAssertTrue(bodyString.contains(pointer.oid))
            return (Data("""
            {"objects":[{"oid":"\(pointer.oid)","size":\(pointer.size)}]}
            """.utf8), 200)
        }

        let uploaded = try await GitLFSService(
            localURL: repoURL,
            credentials: .sshKey(username: "git", privateKey: "test-private-key"),
            transport: transport,
            sshAuthenticator: ssh
        ).uploadObjects([pointer])

        XCTAssertEqual(uploaded, 0)
        XCTAssertEqual(ssh.requests.map(\.operation), [.upload])
    }

    func testGitLFSBatchRefreshesSSHAccessAfterAuthFailure() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSSSHRefresh-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        try """
        [remote "origin"]
            url = git@example.com:owner/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        let realData = Data("refresh token bytes\n".utf8)
        let oid = GitLFSPointer.sha256Hex(for: realData)
        let pointer = GitLFSPointer(oid: oid, size: Int64(realData.count))
        let fileURL = repoURL.appendingPathComponent("asset.bin")
        try Data(pointer.serializedString.utf8).write(to: fileURL)

        var batchAttempts = 0
        var authHeaders: [String] = []
        let ssh = MockGitLFSSSHAuthenticator { _, _ in
            let token = "Bearer token-\(authHeaders.count + 1)"
            return GitLFSAccess(
                href: URL(string: "https://lfs.example.test/owner/vault.git/info/lfs")!,
                headers: ["Authorization": token],
                expiresAt: Date(timeIntervalSince1970: 4_000)
            )
        }

        let transport = MockGitLFSTransport { request, _ in
            if request.url?.absoluteString == "https://lfs.example.test/owner/vault.git/info/lfs/objects/batch" {
                batchAttempts += 1
                authHeaders.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
                if batchAttempts == 1 {
                    return (Data(), 401)
                }
                return (Data("""
                {"objects":[{"oid":"\(oid)","size":\(realData.count),"actions":{"download":{"href":"https://objects.example.test/\(oid)"}}}]}
                """.utf8), 200)
            }

            if request.url?.absoluteString == "https://objects.example.test/\(oid)" {
                return (realData, 200)
            }

            XCTFail("Unexpected LFS request: \(request.url?.absoluteString ?? "<nil>")")
            return (Data(), 404)
        }

        let result = try await GitLFSService(
            localURL: repoURL,
            credentials: .sshKey(username: "git", privateKey: "test-private-key"),
            transport: transport,
            sshAuthenticator: ssh,
            now: { Date(timeIntervalSince1970: 1_000) }
        ).hydrateWorktree()

        XCTAssertEqual(result.downloadedCount, 1)
        XCTAssertEqual(ssh.requests.count, 2)
        XCTAssertEqual(authHeaders, ["Bearer token-1", "Bearer token-2"])
    }

    func testLocalGitServiceStagesLFSTrackedFilesAsPointersAndKeepsHydratedWorktreeClean() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSStage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        try "*.pdf filter=lfs diff=lfs merge=lfs -text\n".write(
            to: repoURL.appendingPathComponent(".gitattributes"),
            atomically: true,
            encoding: .utf8
        )
        let docsURL = repoURL.appendingPathComponent("Docs", isDirectory: true)
        try fm.createDirectory(at: docsURL, withIntermediateDirectories: true)
        let pdfURL = docsURL.appendingPathComponent("Manual.pdf")
        let pdfData = Data("%PDF-1.7\nactual binary-ish content\n".utf8)
        try pdfData.write(to: pdfURL)

        let service = LocalGitService(localURL: repoURL)
        try await service.stageAll()
        _ = try await service.commitLocal(
            message: "Add LFS PDF",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        let committedBlob = try headBlobString(repoURL: repoURL, path: "Docs/Manual.pdf")
        let committedPointer = try XCTUnwrap(GitLFSPointer(data: Data(committedBlob.utf8)))

        XCTAssertEqual(committedPointer.oid, GitLFSPointer.sha256Hex(for: pdfData))
        XCTAssertEqual(committedPointer.size, Int64(pdfData.count))
        XCTAssertEqual(try Data(contentsOf: pdfURL), pdfData)

        let repoInfo = try await service.repoInfo()
        XCTAssertEqual(repoInfo.changeCount, 0)
    }

    func testLocalGitServiceHashesHydratedLFSBytesEvenWhenSizeAndMtimeMatchCache() async throws {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSMirrorClean-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoURL) }

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, repoURL.path, 0), 0)
        if let repo { git_repository_free(repo) }

        try "*.pdf filter=lfs diff=lfs merge=lfs -text\n".write(
            to: repoURL.appendingPathComponent(".gitattributes"),
            atomically: true,
            encoding: .utf8
        )

        let data = Data("previously hydrated pdf bytes\n".utf8)
        let pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: data), size: Int64(data.count))
        try pointer.serializedString.write(to: repoURL.appendingPathComponent("Manual.pdf"), atomically: true, encoding: .utf8)

        let service = LocalGitService(localURL: repoURL)
        try await service.stageAll()
        _ = try await service.commitLocal(
            message: "Add LFS pointer",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        let objectURL = lfsObjectURL(repoURL: repoURL, pointer: pointer)
        try fm.createDirectory(at: objectURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: objectURL)
        try data.write(to: repoURL.appendingPathComponent("Manual.pdf"))

        let mirrorDate = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: mirrorDate], ofItemAtPath: objectURL.path)
        try fm.setAttributes([.modificationDate: mirrorDate], ofItemAtPath: repoURL.appendingPathComponent("Manual.pdf").path)
        let initiallyClean = try await service.repoInfo()
        XCTAssertEqual(initiallyClean.changeCount, 0)

        // Preserve both size and the previously-clean mtime while changing the
        // bytes. Neither the persistent metadata cache nor cached-object mirror
        // may independently prove clean.
        let wrongData = Data(repeating: 0x58, count: data.count)
        try wrongData.write(to: repoURL.appendingPathComponent("Manual.pdf"))
        try fm.setAttributes([.modificationDate: mirrorDate], ofItemAtPath: repoURL.appendingPathComponent("Manual.pdf").path)
        let dirty = try await service.repoInfo()
        XCTAssertEqual(dirty.changeCount, 1)

        try data.write(to: repoURL.appendingPathComponent("Manual.pdf"))
        try fm.setAttributes([.modificationDate: mirrorDate], ofItemAtPath: repoURL.appendingPathComponent("Manual.pdf").path)
        let cleanAgain = try await service.repoInfo()
        XCTAssertEqual(cleanAgain.changeCount, 0)
    }

    func testLocalGitServiceReportsAutoLFSCandidatesWithoutModifyingGitattributes() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-LFSCandidate")
        defer { try? fm.removeItem(at: repoURL) }

        let mediaURL = repoURL.appendingPathComponent("Media", isDirectory: true)
        try fm.createDirectory(at: mediaURL, withIntermediateDirectories: true)
        let movieURL = mediaURL.appendingPathComponent("clip.mov")
        try Data(repeating: 0xAA, count: 4096).write(to: movieURL)

        let service = LocalGitService(localURL: repoURL)
        let candidates = try await service.lfsAutoTrackingCandidates(paths: ["Media/clip.mov"])

        XCTAssertEqual(candidates.map(\.path), ["Media/clip.mov"])
        XCTAssertEqual(candidates.first?.patterns, ["*.mov", "*.MOV"])
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".gitattributes").path))

        try await service.stage(path: "Media/clip.mov")
        _ = try await service.commitLocal(
            message: "Stage without LFS confirmation",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        XCTAssertEqual(try Data(contentsOf: movieURL), Data(repeating: 0xAA, count: 4096))
        XCTAssertNil(GitLFSPointer(data: Data(try headBlobString(repoURL: repoURL, path: "Media/clip.mov").utf8)))
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".gitattributes").path))
    }

    func testLocalGitServiceAutoTracksPDFAsLFSWithoutExistingGitattributes() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-AutoLFSPDF")
        defer { try? fm.removeItem(at: repoURL) }

        let docsURL = repoURL.appendingPathComponent("Docs", isDirectory: true)
        try fm.createDirectory(at: docsURL, withIntermediateDirectories: true)
        let pdfURL = docsURL.appendingPathComponent("Manual.pdf")
        var pdfData = Data("%PDF-1.7\n".utf8)
        pdfData.append(Data(repeating: 0xA5, count: 1024))
        try pdfData.write(to: pdfURL)

        let service = LocalGitService(localURL: repoURL)
        try await service.stageAll(lfsAutoTrack: true)
        _ = try await service.commitLocal(
            message: "Auto-track PDF",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        let committedBlob = try headBlobString(repoURL: repoURL, path: "Docs/Manual.pdf")
        let pointer = try XCTUnwrap(GitLFSPointer(data: Data(committedBlob.utf8)))
        XCTAssertEqual(pointer.oid, GitLFSPointer.sha256Hex(for: pdfData))
        XCTAssertEqual(pointer.size, Int64(pdfData.count))
        XCTAssertEqual(try Data(contentsOf: pdfURL), pdfData)
        XCTAssertTrue(fm.fileExists(atPath: lfsObjectURL(repoURL: repoURL, pointer: pointer).path))

        let attributes = try headBlobString(repoURL: repoURL, path: ".gitattributes")
        XCTAssertTrue(attributes.contains("*.pdf filter=lfs diff=lfs merge=lfs -text"))
    }

    func testLocalGitServiceAutoTracksUppercaseMOVAndAppendsGitattributesRule() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-AutoLFSMOV")
        defer { try? fm.removeItem(at: repoURL) }

        try "*.mp4 filter=lfs diff=lfs merge=lfs -text\n".write(
            to: repoURL.appendingPathComponent(".gitattributes"),
            atomically: true,
            encoding: .utf8
        )

        let videosURL = repoURL.appendingPathComponent("raw/assets/videos", isDirectory: true)
        try fm.createDirectory(at: videosURL, withIntermediateDirectories: true)
        let movURL = videosURL.appendingPathComponent("IMG_3617.MOV")
        var movData = Data("ftypqt  ".utf8)
        movData.append(Data(repeating: 0xCC, count: 4096))
        try movData.write(to: movURL)

        let service = LocalGitService(localURL: repoURL)
        try await service.stageAll(lfsAutoTrack: true)
        _ = try await service.commitLocal(
            message: "Auto-track MOV",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        let committedBlob = try headBlobString(repoURL: repoURL, path: "raw/assets/videos/IMG_3617.MOV")
        let pointer = try XCTUnwrap(GitLFSPointer(data: Data(committedBlob.utf8)))
        XCTAssertEqual(pointer.oid, GitLFSPointer.sha256Hex(for: movData))
        XCTAssertEqual(pointer.size, Int64(movData.count))
        XCTAssertEqual(try Data(contentsOf: movURL), movData)

        let attributes = try headBlobString(repoURL: repoURL, path: ".gitattributes")
        XCTAssertTrue(attributes.contains("*.mp4 filter=lfs diff=lfs merge=lfs -text"))
        XCTAssertTrue(attributes.contains("*.MOV filter=lfs diff=lfs merge=lfs -text"))
    }

    func testLocalGitServiceAutoTracksUnknownLargeBinaryWithExactPathRule() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-AutoLFSUnknownLarge")
        defer { try? fm.removeItem(at: repoURL) }

        let blobsURL = repoURL.appendingPathComponent("raw/assets/blobs", isDirectory: true)
        try fm.createDirectory(at: blobsURL, withIntermediateDirectories: true)
        let blobURL = blobsURL.appendingPathComponent("session.capture")
        let largeData = Data(repeating: 0, count: Int(GitLFSAutoTrackingPolicy.default.largeFileThresholdBytes) + 1)
        try largeData.write(to: blobURL)

        let service = LocalGitService(localURL: repoURL)
        try await service.stageAll(lfsAutoTrack: true)
        _ = try await service.commitLocal(
            message: "Auto-track large binary",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        let committedBlob = try headBlobString(repoURL: repoURL, path: "raw/assets/blobs/session.capture")
        let pointer = try XCTUnwrap(GitLFSPointer(data: Data(committedBlob.utf8)))
        XCTAssertEqual(pointer.oid, GitLFSPointer.sha256Hex(for: largeData))
        XCTAssertEqual(pointer.size, Int64(largeData.count))
        XCTAssertEqual(try Data(contentsOf: blobURL), largeData)
        XCTAssertTrue(fm.fileExists(atPath: lfsObjectURL(repoURL: repoURL, pointer: pointer).path))

        let attributes = try headBlobString(repoURL: repoURL, path: ".gitattributes")
        XCTAssertTrue(attributes.contains("/raw/assets/blobs/session.capture filter=lfs diff=lfs merge=lfs -text"))
    }

    func testLocalGitServiceDoesNotAutoTrackSmallMarkdownFile() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-NoAutoLFSText")
        defer { try? fm.removeItem(at: repoURL) }

        let note = "# Notes\nThis should stay as normal Git text.\n"
        try note.write(to: repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        let service = LocalGitService(localURL: repoURL)
        try await service.stageAll()
        _ = try await service.commitLocal(
            message: "Add markdown",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        let committedBlob = try headBlobString(repoURL: repoURL, path: "README.md")
        XCTAssertEqual(committedBlob, note)
        XCTAssertNil(GitLFSPointer(data: Data(committedBlob.utf8)))
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".gitattributes").path))
    }

    func testLocalGitServiceStagesAndCommitsGitattributesForAutoLFSRule() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-AutoLFSAttributes")
        defer { try? fm.removeItem(at: repoURL) }

        let designURL = repoURL.appendingPathComponent("Design", isDirectory: true)
        try fm.createDirectory(at: designURL, withIntermediateDirectories: true)
        let figURL = designURL.appendingPathComponent("mockup.fig")
        try Data(repeating: 0xFA, count: 256).write(to: figURL)

        let service = LocalGitService(localURL: repoURL)
        try await service.stage(path: "Design/mockup.fig", oldPath: nil, lfsAutoTrack: true)
        _ = try await service.commitLocal(
            message: "Add design asset",
            authorName: "SyncMD Tests",
            authorEmail: "tests@example.com"
        )

        let attributes = try headBlobString(repoURL: repoURL, path: ".gitattributes")
        XCTAssertTrue(attributes.contains("*.fig filter=lfs diff=lfs merge=lfs -text"))
        XCTAssertNotNil(GitLFSPointer(data: Data(try headBlobString(repoURL: repoURL, path: "Design/mockup.fig").utf8)))
    }

    func testLocalGitServicePrePushValidationBlocksLargeStagedNonLFSBlob() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-LFSPrePushBlock")
        defer { try? fm.removeItem(at: repoURL) }

        let bypassURL = repoURL.appendingPathComponent("Bypass", isDirectory: true)
        try fm.createDirectory(at: bypassURL, withIntermediateDirectories: true)
        let largePath = "Bypass/large.customblob"
        let largeURL = repoURL.appendingPathComponent(largePath)
        let largeData = Data(repeating: 0, count: Int(GitLFSAutoTrackingPolicy.default.largeFileThresholdBytes) + 1)
        try largeData.write(to: largeURL)
        try stagePathBypassingLocalGitService(repoURL: repoURL, path: largePath)

        let service = LocalGitService(localURL: repoURL)
        do {
            _ = try await service.commitAndPush(
                message: "Bypass LFS",
                authorName: "SyncMD Tests",
                authorEmail: "tests@example.com",
                pat: ""
            )
            XCTFail("Expected pre-push validation to block the large non-LFS blob")
        } catch LocalGitError.lfsFailed(let message) {
            XCTAssertTrue(message.contains(largePath))
            XCTAssertTrue(message.contains("Git LFS"))
        }
    }

    func testGitLFSSSHHostKeyTrustStoreRemoveTrustForgetsHostAndPersists() throws {
        let trustURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-Trust-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }
        let store = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        try store.trust(algorithm: "ssh-ed25519", fingerprint: "SHA256:a", host: "git.example.com", port: 22)
        try store.trust(algorithm: "ssh-rsa", fingerprint: "SHA256:b", host: "other.example.com", port: 22)
        XCTAssertEqual(store.userEntries().count, 2)

        try store.removeTrust(host: "Git.Example.com", port: 22)

        XCTAssertEqual(store.userEntries().map(\.host), ["other.example.com"])
        XCTAssertThrowsError(try store.validate(algorithm: "ssh-ed25519", fingerprint: "SHA256:a", host: "git.example.com", port: 22))
        let reloaded = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        XCTAssertEqual(reloaded.userEntries().map(\.host), ["other.example.com"])
    }

    func testGitLFSSSHHostKeyTrustStoreAcceptsPersistedTrustedHostKey() throws {
        let trustURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-HostKeys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }

        let store = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        try store.trust(algorithm: "ssh-ed25519", fingerprint: "SHA256:trusted", host: "git.example.com", port: 22)

        let reloaded = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        XCTAssertNoThrow(try reloaded.validate(
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:trusted",
            host: "git.example.com",
            port: 22
        ))
    }

    func testGitLFSSSHHostKeyTrustStoreRejectsUnknownHostKeyWithFingerprintDetails() throws {
        let trustURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-HostKeys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }

        let store = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)

        XCTAssertThrowsError(try store.validate(
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:new-key",
            host: "git.example.com",
            port: 2222
        )) { error in
            guard let trustError = error as? GitLFSSSHHostKeyTrustError,
                  case let .unknownHostKey(host, port, algorithm, fingerprint, sawOtherKeyTypes) = trustError else {
                return XCTFail("Expected unknown host-key trust error, got \(error)")
            }
            XCTAssertEqual(host, "git.example.com")
            XCTAssertEqual(port, 2222)
            XCTAssertEqual(algorithm, "ssh-ed25519")
            XCTAssertEqual(fingerprint, "SHA256:new-key")
            XCTAssertFalse(sawOtherKeyTypes)
            XCTAssertTrue(error.localizedDescription.contains("SHA256:new-key"))
            XCTAssertTrue(error.localizedDescription.contains("git.example.com:2222"))
        }
    }

    func testGitLFSSSHHostKeyTrustStoreRejectsChangedHostKey() throws {
        let trustURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-HostKeys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }

        let store = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        try store.trust(algorithm: "ssh-rsa", fingerprint: "SHA256:old-key", host: "git.example.com", port: 22)

        XCTAssertThrowsError(try store.validate(
            algorithm: "ssh-rsa",
            fingerprint: "SHA256:new-key",
            host: "git.example.com",
            port: 22
        )) { error in
            guard let trustError = error as? GitLFSSSHHostKeyTrustError,
                  case let .changedHostKey(host, port, algorithm, expected, actual) = trustError else {
                return XCTFail("Expected changed host-key trust error, got \(error)")
            }
            XCTAssertEqual(host, "git.example.com")
            XCTAssertEqual(port, 22)
            XCTAssertEqual(algorithm, "ssh-rsa")
            XCTAssertEqual(expected, "SHA256:old-key")
            XCTAssertEqual(actual, "SHA256:new-key")
            XCTAssertTrue(error.localizedDescription.contains("changed"))
            XCTAssertTrue(error.localizedDescription.contains("SHA256:old-key"))
            XCTAssertTrue(error.localizedDescription.contains("SHA256:new-key"))
        }
    }

    func testGitLFSSSHHostKeyTrustStoreTreatsUnseenAlgorithmAsUnknownNotChanged() throws {
        // Regression: the git transport (libssh2) and the Git LFS transport
        // (NIOSSH) negotiate different host-key algorithms against the same
        // server. A second key type must prompt for trust, not claim a
        // man-in-the-middle attack.
        let trustURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-HostKeys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }

        let store = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        try store.trust(algorithm: "ssh-rsa", fingerprint: "SHA256:rsa-key", host: "git.example.com", port: 22)

        XCTAssertThrowsError(try store.validate(
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:ed25519-key",
            host: "git.example.com",
            port: 22
        )) { error in
            guard let trustError = error as? GitLFSSSHHostKeyTrustError,
                  case let .unknownHostKey(_, _, algorithm, fingerprint, sawOtherKeyTypes) = trustError else {
                return XCTFail("Expected unknown host-key trust error for unseen algorithm, got \(error)")
            }
            XCTAssertEqual(algorithm, "ssh-ed25519")
            XCTAssertEqual(fingerprint, "SHA256:ed25519-key")
            XCTAssertTrue(sawOtherKeyTypes)
        }

        // Once trusted, both key types validate side by side.
        try store.trust(algorithm: "ssh-ed25519", fingerprint: "SHA256:ed25519-key", host: "git.example.com", port: 22)
        XCTAssertNoThrow(try store.validate(
            algorithm: "ssh-rsa",
            fingerprint: "SHA256:rsa-key",
            host: "git.example.com",
            port: 22
        ))
        XCTAssertNoThrow(try store.validate(
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:ed25519-key",
            host: "git.example.com",
            port: 22
        ))
    }

    func testGitLFSSSHHostKeyTrustStoreAcceptsSameKeyPresentedUnderDifferentAlgorithmLabel() throws {
        // The same key material presented by the other SSH stack (e.g. an
        // algorithm the parser could not resolve) matches the existing pin.
        let trustURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-HostKeys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }

        let store = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        try store.trust(algorithm: "ssh-ed25519", fingerprint: "SHA256:same-key", host: "git.example.com", port: 22)

        XCTAssertNoThrow(try store.validate(
            algorithm: "ssh-unknown",
            fingerprint: "SHA256:same-key",
            host: "git.example.com",
            port: 22
        ))
    }

    func testGitLFSSSHHostKeyTrustStoreLegacyPinWithoutAlgorithmStillValidatesAndPromptsForNewKeys() throws {
        // Pins persisted by builds before per-algorithm pinning keep working:
        // the same fingerprint is accepted (regardless of which stack
        // presents it), and a different fingerprint prompts for trust
        // instead of accusing a man-in-the-middle.
        let trustURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-HostKeys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }

        let legacyJSON = """
        [{"host":"git.example.com","port":22,"fingerprint":"SHA256:legacy-key"}]
        """
        try legacyJSON.write(to: trustURL, atomically: true, encoding: .utf8)

        let store = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        XCTAssertNoThrow(try store.validate(
            algorithm: "ecdsa-sha2-nistp256",
            fingerprint: "SHA256:legacy-key",
            host: "git.example.com",
            port: 22
        ))

        XCTAssertThrowsError(try store.validate(
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:different-key",
            host: "git.example.com",
            port: 22
        )) { error in
            guard let trustError = error as? GitLFSSSHHostKeyTrustError,
                  case .unknownHostKey = trustError else {
                return XCTFail("Expected unknown host-key prompt for unseen key after legacy pin, got \(error)")
            }
        }
    }

    func testGitLFSSSHHostKeyTrustStorePreservesLegacyPinsWhenTrustingNewKeys() throws {
        // A user upgrades, then trusts a second key type: the pre-upgrade pin
        // must stay on disk (other SSH stacks still present that key), and a
        // legacy fingerprint that later gets pinned under a concrete
        // algorithm is finally dropped from the legacy bucket.
        let trustURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-HostKeys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }

        let legacyJSON = """
        [{"host":"git.example.com","port":22,"fingerprint":"SHA256:legacy-rsa"}]
        """
        try legacyJSON.write(to: trustURL, atomically: true, encoding: .utf8)

        let store = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        try store.trust(algorithm: "ssh-ed25519", fingerprint: "SHA256:ed25519-new", host: "git.example.com", port: 22)

        let reloaded = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        XCTAssertNoThrow(try reloaded.validate(
            algorithm: "ssh-rsa",
            fingerprint: "SHA256:legacy-rsa",
            host: "git.example.com",
            port: 22
        ))
        XCTAssertNoThrow(try reloaded.validate(
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:ed25519-new",
            host: "git.example.com",
            port: 22
        ))

        // Pinning the legacy fingerprint under a real algorithm retires the
        // legacy bucket entry.
        try reloaded.trust(algorithm: "ssh-rsa", fingerprint: "SHA256:legacy-rsa", host: "git.example.com", port: 22)
        let reloadedAgain = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        let pins = reloadedAgain.trustedFingerprints(forHost: "git.example.com", port: 22)
        XCTAssertEqual(pins.legacyFingerprints, [])
        XCTAssertEqual(pins.algorithms["ssh-rsa"], "SHA256:legacy-rsa")
        XCTAssertEqual(pins.algorithms["ssh-ed25519"], "SHA256:ed25519-new")
    }

    func testGitLFSSSHHostKeyTrustStorePreseedsGitHubPublishedFingerprints() throws {
        let trustURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-HostKeys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }

        let store = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)

        // All three published key types validate with no prior user action,
        // mirroring the first-use experience for HTTPS with bundled roots.
        XCTAssertNoThrow(try store.validate(
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU",
            host: "github.com",
            port: 22
        ))
        XCTAssertNoThrow(try store.validate(
            algorithm: "ecdsa-sha2-nistp256",
            fingerprint: "SHA256:p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM",
            host: "GitHub.com",
            port: 22
        ))
        XCTAssertNoThrow(try store.validate(
            algorithm: "ssh-rsa",
            fingerprint: "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s",
            host: "github.com",
            port: 22
        ))

        // A same-algorithm key mismatch is still a hard failure.
        XCTAssertThrowsError(try store.validate(
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:attacker-key",
            host: "github.com",
            port: 22
        )) { error in
            guard let trustError = error as? GitLFSSSHHostKeyTrustError,
                  case .changedHostKey = trustError else {
                return XCTFail("Expected changed host-key error for mismatched GitHub seed, got \(error)")
            }
        }

        // Seeds are not persisted: the file stays empty and other hosts
        // still go through trust-on-first-use.
        XCTAssertFalse(FileManager.default.fileExists(atPath: trustURL.path))
        XCTAssertThrowsError(try store.validate(
            algorithm: "ssh-ed25519",
            fingerprint: "SHA256:any",
            host: "ssh.github.com",
            port: 443
        )) { error in
            guard let trustError = error as? GitLFSSSHHostKeyTrustError,
                  case .unknownHostKey = trustError else {
                return XCTFail("Expected unknown host-key error for unseeded host, got \(error)")
            }
        }
    }

    func testGitLFSSSHHostKeyAlgorithmParsesNIOSSHPublicKeyBlob() throws {
        let openSSHPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFheFfz6xC6XuekPEypFPgzjaQ2eoSjs05mEt09RJwl7 test@fixture"
        let key = try NIOSSHPublicKey(openSSHPublicKey: openSSHPublicKey)
        XCTAssertEqual(GitLFSSSHHostKeyAlgorithm.name(forNIOSSHPublicKey: key), "ssh-ed25519")
    }

    func testGitLFSSSHHostKeyTrustStoreKeepsHostPortsDistinct() throws {
        let trustURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-HostKeys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: trustURL) }

        let store = GitLFSSSHHostKeyFileTrustStore(fileURL: trustURL)
        try store.trust(algorithm: "ssh-rsa", fingerprint: "SHA256:port-22", host: "git.example.com", port: 22)

        XCTAssertNoThrow(try store.validate(
            algorithm: "ssh-rsa",
            fingerprint: "SHA256:port-22",
            host: "git.example.com",
            port: 22
        ))
        XCTAssertThrowsError(try store.validate(
            algorithm: "ssh-rsa",
            fingerprint: "SHA256:port-22",
            host: "git.example.com",
            port: 2222
        )) { error in
            guard let trustError = error as? GitLFSSSHHostKeyTrustError,
                  case .unknownHostKey = trustError else {
                return XCTFail("Expected unknown host-key trust error for distinct port, got \(error)")
            }
        }

        try store.trust(algorithm: "ssh-rsa", fingerprint: "SHA256:port-2222", host: "git.example.com", port: 2222)
        XCTAssertNoThrow(try store.validate(
            algorithm: "ssh-rsa",
            fingerprint: "SHA256:port-2222",
            host: "git.example.com",
            port: 2222
        ))
        XCTAssertThrowsError(try store.validate(
            algorithm: "ssh-rsa",
            fingerprint: "SHA256:port-2222",
            host: "git.example.com",
            port: 22
        )) { error in
            guard let trustError = error as? GitLFSSSHHostKeyTrustError,
                  case .changedHostKey = trustError else {
                return XCTFail("Expected changed host-key trust error for the separately-pinned port, got \(error)")
            }
        }
    }

    func testGitLFSCreateLockPostsLocksAPI() async throws {
        let repoURL = try makeLFSLockingRepo()
        defer { try? FileManager.default.removeItem(at: repoURL) }

        let transport = MockGitLFSTransport { request, body in
            XCTAssertEqual(request.url?.absoluteString, "https://git.example.com/team/vault.git/info/lfs/locks")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.git-lfs+json")
            let bodyData = try XCTUnwrap(body)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            XCTAssertEqual(json["path"] as? String, "Docs/Manual.pdf")
            let ref = try XCTUnwrap(json["ref"] as? [String: Any])
            XCTAssertEqual(ref["name"] as? String, "refs/heads/main")
            return (Data("""
            {"lock":{"id":"lock-1","path":"Docs/Manual.pdf","locked_at":"2026-05-14T12:00:00Z","owner":{"name":"Cody"}}}
            """.utf8), 200)
        }

        let lock = try await GitLFSService(
            localURL: repoURL,
            credentials: .httpsToken(username: "cody", password: "secret"),
            transport: transport
        ).createLock(path: "Docs/Manual.pdf", refName: "refs/heads/main")

        XCTAssertEqual(lock?.id, "lock-1")
        XCTAssertEqual(lock?.path, "Docs/Manual.pdf")
        XCTAssertEqual(lock?.owner?.name, "Cody")
        XCTAssertEqual(lock?.lockedAt, ISO8601DateFormatter().date(from: "2026-05-14T12:00:00Z"))
    }

    func testGitLFSListLocksUsesLocksAPI() async throws {
        let repoURL = try makeLFSLockingRepo()
        defer { try? FileManager.default.removeItem(at: repoURL) }

        let transport = MockGitLFSTransport { request, body in
            XCTAssertNil(body)
            XCTAssertEqual(request.httpMethod, "GET")
            let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.path, "/team/vault.git/info/lfs/locks")
            XCTAssertEqual(components.queryItems?.first(where: { $0.name == "path" })?.value, "Docs/Manual.pdf")
            return (Data("""
            {"locks":[{"id":"lock-1","path":"Docs/Manual.pdf","locked_at":"2026-05-14T12:00:00Z","owner":{"name":"Cody"}}],"next_cursor":"next-page"}
            """.utf8), 200)
        }

        let result = try await GitLFSService(
            localURL: repoURL,
            credentials: .none,
            transport: transport
        ).listLocks(path: "Docs/Manual.pdf")

        XCTAssertEqual(result.locks.map(\.id), ["lock-1"])
        XCTAssertEqual(result.nextCursor, "next-page")
    }

    func testGitLFSUnlockLockPostsUnlockAPI() async throws {
        let repoURL = try makeLFSLockingRepo()
        defer { try? FileManager.default.removeItem(at: repoURL) }

        let transport = MockGitLFSTransport { request, body in
            XCTAssertEqual(request.url?.absoluteString, "https://git.example.com/team/vault.git/info/lfs/locks/lock-1/unlock")
            XCTAssertEqual(request.httpMethod, "POST")
            let bodyString = String(data: try XCTUnwrap(body), encoding: .utf8) ?? ""
            XCTAssertTrue(bodyString.contains("\"force\":true"))
            return (Data("""
            {"lock":{"id":"lock-1","path":"Docs/Manual.pdf","locked_at":"2026-05-14T12:00:00Z","owner":{"name":"Cody"}}}
            """.utf8), 200)
        }

        let lock = try await GitLFSService(
            localURL: repoURL,
            credentials: .none,
            transport: transport
        ).unlockLock(id: "lock-1", force: true)

        XCTAssertEqual(lock?.id, "lock-1")
        XCTAssertEqual(lock?.path, "Docs/Manual.pdf")
    }

    func testGitLFSVerifyLocksReturnsOursAndTheirs() async throws {
        let repoURL = try makeLFSLockingRepo()
        defer { try? FileManager.default.removeItem(at: repoURL) }

        let transport = MockGitLFSTransport { request, body in
            XCTAssertEqual(request.url?.absoluteString, "https://git.example.com/team/vault.git/info/lfs/locks/verify")
            XCTAssertEqual(request.httpMethod, "POST")
            let bodyData = try XCTUnwrap(body)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            let ref = try XCTUnwrap(json["ref"] as? [String: Any])
            XCTAssertEqual(ref["name"] as? String, "refs/heads/main")
            return (Data("""
            {"ours":[{"id":"ours-1","path":"Mine.pdf","locked_at":"2026-05-14T12:00:00Z","owner":{"name":"Cody"}}],"theirs":[{"id":"theirs-1","path":"Theirs.pdf","locked_at":"2026-05-14T12:01:00Z","owner":{"name":"Alex"}}],"next_cursor":"cursor-2"}
            """.utf8), 200)
        }

        let result = try await GitLFSService(
            localURL: repoURL,
            credentials: .none,
            transport: transport
        ).verifyLocks(refName: "refs/heads/main")

        XCTAssertTrue(result.lockingSupported)
        XCTAssertEqual(result.ours.map(\.path), ["Mine.pdf"])
        XCTAssertEqual(result.theirs.map(\.owner?.name), ["Alex"])
        XCTAssertEqual(result.nextCursor, "cursor-2")
    }

    func testGitLFSPushVerificationBlocksChangedFileLockedBySomeoneElse() async throws {
        let repoURL = try makeLFSLockingRepo(attributes: "*.pdf filter=lfs diff=lfs merge=lfs -text lockable\n")
        defer { try? FileManager.default.removeItem(at: repoURL) }

        let transport = MockGitLFSTransport { request, _ in
            XCTAssertEqual(request.url?.absoluteString, "https://git.example.com/team/vault.git/info/lfs/locks/verify")
            return (Data("""
            {"ours":[],"theirs":[{"id":"theirs-1","path":"Docs/Manual.pdf","locked_at":"2026-05-14T12:01:00Z","owner":{"name":"Alex"}}]}
            """.utf8), 200)
        }

        let service = GitLFSService(localURL: repoURL, credentials: .none, transport: transport)

        do {
            try await service.verifyPushAllowed(
                changedPaths: ["Docs/Manual.pdf", "README.md"],
                refName: "refs/heads/main"
            )
            XCTFail("Expected push verification to reject another user's lock")
        } catch LocalGitError.lfsFailed(let message) {
            XCTAssertTrue(message.contains("Docs/Manual.pdf"))
            XCTAssertTrue(message.contains("Alex"))
        }
    }

    func testGitLFSUnsupportedLockingDegradesCleanly() async throws {
        let repoURL = try makeLFSLockingRepo(attributes: "*.pdf filter=lfs diff=lfs merge=lfs -text lockable\n")
        defer { try? FileManager.default.removeItem(at: repoURL) }

        var requestCount = 0
        let transport = MockGitLFSTransport { _, _ in
            requestCount += 1
            return (Data(), 501)
        }
        let service = GitLFSService(localURL: repoURL, credentials: .none, transport: transport)

        let result = try await service.verifyLocks(refName: "refs/heads/main")
        XCTAssertFalse(result.lockingSupported)
        XCTAssertTrue(GitLFSAttributes.load(from: repoURL).isLockable(path: "Docs/Manual.pdf"))
        try await service.verifyPushAllowed(changedPaths: ["Docs/Manual.pdf"], refName: "refs/heads/main")
        XCTAssertEqual(requestCount, 2)
    }

    // MARK: - File browser deep navigation (regression: /private/var symlink)

    /// Reproduces the platform mechanism behind the "subfolders two levels
    /// deep always show as Empty Directory" bug (user report, 2.5.2/2.5.3).
    ///
    /// On iOS the app's Documents URL arrives through the `/var ->
    /// /private/var` symlink, while `contentsOfDirectory` returns child URLs
    /// with symlinks RESOLVED. The old `FileBrowserView` derived each row's
    /// relative path by prefix-stripping the vault path off `url.path`:
    /// the prefix check failed, the code silently fell back to the bare entry
    /// name, and navigation to `<vault>/lib` (a path that does not exist)
    /// threw — which `try?` converted into "Empty Directory". Depth 1 kept
    /// working only because the fallback name coincides with the correct
    /// relative path. The simulator never caught it because its container
    /// paths contain no symlinked ancestors.
    func testFileBrowserListingSurvivesSymlinkedVaultAncestor() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("filebrowser-symlink-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        // <root>/real/vault mirrors /private/var/mobile/.../Documents/<vault>
        // and <root>/varlike mirrors the unresolved /var/mobile/... form: the
        // symlink is an ANCESTOR of the enumerated directory, exactly like
        // /var -> /private/var on device. (Note: making the symlink the final
        // component instead makes the URL-based contentsOfDirectory fail
        // outright, which is a different FileManager quirk.)
        let vault = root.appendingPathComponent("real/vault", isDirectory: true)
        try fm.createDirectory(
            at: vault.appendingPathComponent("src/lib", isDirectory: true),
            withIntermediateDirectories: true
        )
        fm.createFile(atPath: vault.appendingPathComponent("src/lib/store.js").path, contents: nil)
        fm.createFile(atPath: vault.appendingPathComponent("svelte.config.js").path, contents: nil)

        let unresolvedVar = root.appendingPathComponent("varlike", isDirectory: true)
        try fm.createSymbolicLink(at: unresolvedVar, withDestinationURL: root.appendingPathComponent("real", isDirectory: true))
        let unresolvedVault = unresolvedVar.appendingPathComponent("vault", isDirectory: true)

        // Precondition: child URLs come back with symlinks resolved, so their
        // paths do NOT share the unresolved vault prefix. This is the platform
        // behaviour that broke prefix-based relative-path math on device.
        let rawChildren = try fm.contentsOfDirectory(
            at: unresolvedVault,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        )
        XCTAssertTrue(
            rawChildren.contains { !$0.path.hasPrefix(unresolvedVault.path) },
            "Test premise: enumeration through a symlinked ancestor resolves child URLs"
        )

        // Level 0: rows are navigable by name.
        let level0 = try FileBrowserView.listContents(of: unresolvedVault, parentRelativePath: "")
        XCTAssertEqual(
            Set(level0.map(\.relativePath)),
            ["src", "svelte.config.js"]
        )

        // Level 1: relative path must be "src" + name, not just the name.
        let level1 = try FileBrowserView.listContents(
            of: unresolvedVault.appendingPathComponent("src"),
            parentRelativePath: "src"
        )
        XCTAssertEqual(level1.map(\.relativePath), ["src/lib"])
        XCTAssertTrue(level1[0].isDirectory)

        // Level 2: resolves to src/lib and actually lists its files. Under the
        // old bug this enumerated <vault>/lib (nonexistent) and threw.
        let level2 = try FileBrowserView.listContents(
            of: unresolvedVault.appendingPathComponent(level1[0].relativePath),
            parentRelativePath: level1[0].relativePath
        )
        XCTAssertEqual(level2.map(\.relativePath), ["src/lib/store.js"])

        // And the old fallback path really is invalid: <vault>/lib does not exist.
        XCTAssertFalse(
            fm.fileExists(atPath: unresolvedVault.appendingPathComponent("lib").path),
            "The depth-1 fallback name must not resolve at depth 2"
        )
    }

    /// Issue #65: dot-files such as `.obsidian/` and `.gitignore` can be shown
    /// on request, but the repository's `.git` directory never is.
    func testFileBrowserListsDotFilesOnlyWhenRequestedAndNeverGitDirectory() throws {
        let fm = FileManager.default
        let vault = fm.temporaryDirectory.appendingPathComponent("hidden-files-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: vault) }
        try fm.createDirectory(at: vault.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: vault.appendingPathComponent(".obsidian", isDirectory: true), withIntermediateDirectories: true)
        fm.createFile(atPath: vault.appendingPathComponent(".obsidian/app.json").path, contents: Data("{}".utf8))
        fm.createFile(atPath: vault.appendingPathComponent(".gitignore").path, contents: Data("*.tmp\n".utf8))
        fm.createFile(atPath: vault.appendingPathComponent(".DS_Store").path, contents: nil)
        fm.createFile(atPath: vault.appendingPathComponent("Note.md").path, contents: nil)

        let defaultListing = try FileBrowserView.listContents(of: vault, parentRelativePath: "")
        XCTAssertEqual(defaultListing.map(\.relativePath), ["Note.md"])

        let withHidden = try FileBrowserView.listContents(of: vault, parentRelativePath: "", includeHidden: true)
        XCTAssertEqual(withHidden.map(\.relativePath), [".obsidian", ".gitignore", "Note.md"])
        XCTAssertTrue(withHidden[0].isDirectory)

        let nested = try FileBrowserView.listContents(
            of: vault.appendingPathComponent(".obsidian"),
            parentRelativePath: ".obsidian",
            includeHidden: true
        )
        XCTAssertEqual(nested.map(\.relativePath), [".obsidian/app.json"])
    }

    /// Issue #267: sort by name / created / modified, both directions, folders first.
    func testFileBrowserSortOptions() throws {
        let fm = FileManager.default
        let vault = fm.temporaryDirectory.appendingPathComponent("sort-files-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: vault) }
        try fm.createDirectory(at: vault.appendingPathComponent("Zdir", isDirectory: true), withIntermediateDirectories: true)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // created order: b, c, a; modified order: b, a, c. Modified stays >= created
        // because setting an earlier mtime also pulls the creation date back.
        let specs: [(String, TimeInterval, TimeInterval)] = [("a.md", 200, 300), ("b.md", 100, 200), ("c.md", 150, 400)]
        for (name, created, modified) in specs {
            let url = vault.appendingPathComponent(name)
            fm.createFile(atPath: url.path, contents: nil)
            try fm.setAttributes([.creationDate: base.addingTimeInterval(created),
                                  .modificationDate: base.addingTimeInterval(modified)], ofItemAtPath: url.path)
        }
        func names(_ field: FileSortField, _ asc: Bool) throws -> [String] {
            try FileBrowserView.listContents(of: vault, parentRelativePath: "", sort: FileSort(field: field, ascending: asc)).map(\.name)
        }
        XCTAssertEqual(try names(.name, true), ["Zdir", "a.md", "b.md", "c.md"])
        XCTAssertEqual(try names(.name, false), ["Zdir", "c.md", "b.md", "a.md"])
        XCTAssertEqual(try names(.created, true), ["Zdir", "b.md", "c.md", "a.md"])
        XCTAssertEqual(try names(.created, false), ["Zdir", "a.md", "c.md", "b.md"])
        XCTAssertEqual(try names(.modified, true), ["Zdir", "b.md", "a.md", "c.md"])
        XCTAssertEqual(try names(.modified, false), ["Zdir", "c.md", "a.md", "b.md"])
    }

    // MARK: - RepositoryPushRunner / pushOnly / syncRepository (Issue #32)

    /// A status entry that is already staged — the fake never mutates its
    /// `repoInfoResult`, so an `indexStatus` entry makes the staging
    /// loop succeed on the first pass.
    private static func stagedEntry(path: String = "Note.md") -> GitStatusEntry {
        GitStatusEntry(path: path, indexStatus: .modified, workTreeStatus: nil)
    }

    /// A work-tree-only entry the fake can never stage — exercises the
    /// "saw changes but couldn't stage them" failure path.
    private static func unstagedEntry(path: String = "Note.md") -> GitStatusEntry {
        GitStatusEntry(path: path, indexStatus: nil, workTreeStatus: .modified)
    }

    @MainActor
    func testRepositoryPushRunnerMapsSuccess() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let pushedSHA = "abc123abc123abc123abc123abc123abc123abc1"
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main",
            commitSHA: fixture.repoInfo.commitSHA,
            changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        fixture.repository.commitAndPushResult = .success(LocalPushResult(commitSHA: pushedSHA))

        let serialized = SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL)
        let result = await RepositoryPushRunner().run(
            serialized: serialized,
            repo: fixture.repoConfig,
            credentials: "pat",
            message: nil
        )

        XCTAssertEqual(result, .pushed(commitSHA: pushedSHA))
        XCTAssertEqual(fixture.repository.commitAndPushMessages, ["Update from GitSync.md"])
    }

    @MainActor
    func testRepositoryPushRunnerDefaultsEmptyMessageToStandardCommit() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main",
            commitSHA: fixture.repoInfo.commitSHA,
            changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        fixture.repository.commitAndPushResult = .success(LocalPushResult(commitSHA: fixture.repoInfo.commitSHA))

        let serialized = SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL)
        _ = await RepositoryPushRunner().run(
            serialized: serialized,
            repo: fixture.repoConfig,
            credentials: "pat",
            message: "   "
        )

        XCTAssertEqual(
            fixture.repository.commitAndPushMessages,
            ["Update from GitSync.md"],
            "A blank message must fall back to the default commit message"
        )
    }

    @MainActor
    func testRepositoryPushRunnerSkipsWholeTreeStagingForCleanVault() async throws {
        // A clean 11k-file vault spent minutes in eight whole-tree stage passes.
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let serialized = SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL)
        let result = await RepositoryPushRunner().run(
            serialized: serialized,
            repo: fixture.repoConfig,
            credentials: "pat",
            message: nil
        )

        XCTAssertEqual(result, .noChanges)
        XCTAssertTrue(fixture.repository.stagedPaths.isEmpty, "A clean vault must not run a whole-tree stage")
        XCTAssertLessThanOrEqual(fixture.repository.repoInfoCallCount, 3, "A clean vault needs only a HEAD read and one status read")
    }

    @MainActor
    func testRepositoryPushRunnerStagesWorktreeChangesOnceThenSettles() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let modified = LocalRepoInfo(
            branch: "main",
            commitSHA: fixture.repoInfo.commitSHA,
            changeCount: 1,
            statusEntries: [Self.unstagedEntry(path: "Inbox.md")]
        )
        let staged = LocalRepoInfo(
            branch: "main",
            commitSHA: fixture.repoInfo.commitSHA,
            changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        // HEAD read, then the first settle pass sees the worktree edit;
        // every later read sees it staged.
        fixture.repository.repoInfoResults = [.success(modified), .success(modified)]
        fixture.repository.repoInfoResult = staged
        fixture.repository.commitAndPushResult = .success(LocalPushResult(commitSHA: fixture.repoInfo.commitSHA))

        let serialized = SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL)
        _ = await RepositoryPushRunner().run(
            serialized: serialized,
            repo: fixture.repoConfig,
            credentials: "pat",
            message: nil
        )

        XCTAssertEqual(fixture.repository.stagedPaths, ["*"], "Stage the whole tree only while worktree changes remain")
        XCTAssertEqual(fixture.repository.commitAndPushMessages, ["Update from GitSync.md"])
        XCTAssertLessThan(
            fixture.repository.repoInfoCallCount,
            1 + RepositoryPushRunner.maxStagingSettlePasses,
            "Two quiet status reads must end the settle window early"
        )
    }

    @MainActor
    func testRepositoryPushRunnerMapsNoChangesWithoutCommitting() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }

        let serialized = SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL)
        let result = await RepositoryPushRunner().run(
            serialized: serialized,
            repo: fixture.repoConfig,
            credentials: "pat",
            message: nil
        )

        XCTAssertEqual(result, .noChanges)
        XCTAssertTrue(
            fixture.repository.commitAndPushMessages.isEmpty,
            "Nothing must be committed when there are no changes"
        )
    }

    @MainActor
    func testRepositoryPushRunnerMapsAuthenticationFailure() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main",
            commitSHA: fixture.repoInfo.commitSHA,
            changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        fixture.repository.commitAndPushResult = .failure(LocalGitError.authenticationFailed("bad PAT"))

        let serialized = SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL)
        let result = await RepositoryPushRunner().run(
            serialized: serialized,
            repo: fixture.repoConfig,
            credentials: "pat",
            message: nil
        )

        guard case .authenticationOrTrustRequired(let message, let trustError) = result else {
            return XCTFail("Expected authenticationOrTrustRequired, got \(result)")
        }
        XCTAssertTrue(message.contains("bad PAT"))
        XCTAssertNil(trustError)
    }

    @MainActor
    func testRepositoryPushRunnerFailsWhenChangesCannotBeStaged() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main",
            commitSHA: fixture.repoInfo.commitSHA,
            changeCount: 1,
            statusEntries: [Self.unstagedEntry()]
        )
        fixture.repository.commitAndPushResult = .success(LocalPushResult(commitSHA: fixture.repoInfo.commitSHA))

        let serialized = SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL)
        let result = await RepositoryPushRunner().run(
            serialized: serialized,
            repo: fixture.repoConfig,
            credentials: "pat",
            message: nil
        )

        guard case .failed(let message) = result else {
            return XCTFail("Expected failed, got \(result)")
        }
        XCTAssertTrue(message.contains("stage"), "Failure should explain staging, got: \(message)")
        XCTAssertTrue(
            fixture.repository.commitAndPushMessages.isEmpty,
            "A half-staged tree must never be committed or pushed"
        )
    }

    @MainActor
    func testRepositoryPushRunnerBlocksActiveConflictBeforeStageAll() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.conflictSessionResult = ConflictSession(kind: .cherryPick, unmergedPaths: ["Note.md"])
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
            statusEntries: [Self.unstagedEntry()]
        )

        let result = await RepositoryPushRunner().run(
            serialized: SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL),
            repo: fixture.repoConfig, credentials: "pat", message: nil
        )

        guard case .blocked(let message) = result else { return XCTFail("Expected conflict block, got \(result)") }
        XCTAssertTrue(message.localizedCaseInsensitiveContains("conflict"))
        XCTAssertGreaterThanOrEqual(fixture.repository.conflictSessionCallCount, 1)
        XCTAssertTrue(fixture.repository.stagedPaths.isEmpty)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    func testRepositoryPushRunnerPreservesRealLocalGitConflictSessionWithoutStaging() async throws {
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-ConflictPushGuard")
        defer { try? FileManager.default.removeItem(at: repoURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let service = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        _ = try await service.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let baseBranch = try await service.repoInfo().branch
        try await service.createBranch(name: "feature")
        try await service.switchBranch(name: "feature")
        try "feature\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        _ = try await service.commitLocal(message: "Feature", authorName: "Tests", authorEmail: "tests@example.com")
        try await service.switchBranch(name: baseBranch)
        try "main\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        let mainSHA = try await service.commitLocal(message: "Main", authorName: "Tests", authorEmail: "tests@example.com")
        do {
            _ = try await service.mergeBranch(name: "feature", authorName: "Tests", authorEmail: "tests@example.com")
        } catch {
            // Expected: the service leaves a typed conflict session for manual resolution.
        }
        let conflictBeforePush = try await service.conflictSession()
        XCTAssertTrue(conflictBeforePush.isActive)

        let repo = RepoConfig(
            repoURL: "owner/conflicted", branch: baseBranch, authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: repoURL.lastPathComponent
        )
        let result = await RepositoryPushRunner().run(
            serialized: SerializedGitRepository(base: service, localURL: repoURL),
            repo: repo, credentials: "", message: nil
        )

        guard case .blocked = result else { return XCTFail("Expected active conflict to block push, got \(result)") }
        let finalInfo = try await service.repoInfo()
        let conflictAfterPush = try await service.conflictSession()
        XCTAssertEqual(finalInfo.commitSHA, mainSHA)
        XCTAssertTrue(conflictAfterPush.isActive)
    }

    func testLocalGitOrdinaryStageAndCommitPreserveActiveConflictIndex() async throws {
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-ConflictStageGuard")
        defer { try? FileManager.default.removeItem(at: repoURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let service = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        _ = try await service.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let baseBranch = try await service.repoInfo().branch
        try await service.createBranch(name: "feature")
        try await service.switchBranch(name: "feature")
        try "feature\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        _ = try await service.commitLocal(message: "Feature", authorName: "Tests", authorEmail: "tests@example.com")
        try await service.switchBranch(name: baseBranch)
        try "main\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        let mainSHA = try await service.commitLocal(message: "Main", authorName: "Tests", authorEmail: "tests@example.com")
        _ = try? await service.mergeBranch(name: "feature", authorName: "Tests", authorEmail: "tests@example.com")
        let before = try await service.conflictSession()
        XCTAssertTrue(before.isActive)
        XCTAssertFalse(before.unmergedPaths.isEmpty)

        do {
            try await service.stageAll()
            XCTFail("Ordinary stage-all must reject an active conflict")
        } catch {}
        do {
            _ = try await service.commitLocal(message: "Must not commit", authorName: "Tests", authorEmail: "tests@example.com")
            XCTFail("Ordinary commit must reject an active conflict")
        } catch {}

        let after = try await service.conflictSession()
        XCTAssertEqual(after.kind, before.kind)
        XCTAssertEqual(after.unmergedPaths, before.unmergedPaths)
        let finalSHA = try await service.repoInfo().commitSHA
        XCTAssertEqual(finalSHA, mainSHA)
    }

    func testLocalGitStageAllPreservesConflictIntroducedAtMutationBoundary() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-ConflictStageRace")
        defer { try? fm.removeItem(at: repoURL) }
        let noteURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        _ = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let baseBranch = try await setup.repoInfo().branch
        try await setup.createBranch(name: "feature")
        try await setup.switchBranch(name: "feature")
        try "feature\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        _ = try await setup.commitLocal(message: "Feature", authorName: "Tests", authorEmail: "tests@example.com")
        try await setup.switchBranch(name: baseBranch)
        try "main\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let mainSHA = try await setup.commitLocal(message: "Main", authorName: "Tests", authorEmail: "tests@example.com")

        let reachedWriteBoundary = expectation(description: "stage-all reached guarded index write")
        let releaseWriteBoundary = DispatchSemaphore(value: 0)
        let guarded = LocalGitService(localURL: repoURL, stageAllBeforeWrite: {
            reachedWriteBoundary.fulfill()
            releaseWriteBoundary.wait()
        })
        let stageTask = Task { try await guarded.stageAll() }
        await fulfillment(of: [reachedWriteBoundary], timeout: 2)

        // Simulate an external Git client producing an unmerged index after the
        // runner's preflight but before ordinary staging writes. Removing the
        // merge markers leaves repository state NONE while preserving stages
        // 1/2/3, the exact race that must not be collapsed by `git add -A`.
        _ = try? await setup.mergeBranch(
            name: "feature",
            authorName: "Tests",
            authorEmail: "tests@example.com"
        )
        let gitDirectory = repoURL.appendingPathComponent(".git", isDirectory: true)
        for marker in ["MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "AUTO_MERGE"] {
            try? fm.removeItem(at: gitDirectory.appendingPathComponent(marker))
        }
        let conflictBeforeRelease = try await setup.conflictSession()
        XCTAssertTrue(conflictBeforeRelease.isActive)
        XCTAssertEqual(conflictBeforeRelease.kind, .none)
        XCTAssertFalse(conflictBeforeRelease.unmergedPaths.isEmpty)

        releaseWriteBoundary.signal()
        do {
            try await stageTask.value
            XCTFail("Stage-all must reject an index conflict introduced at the write boundary")
        } catch {}

        let conflictAfter = try await setup.conflictSession()
        XCTAssertEqual(conflictAfter.kind, .none)
        XCTAssertEqual(conflictAfter.unmergedPaths, conflictBeforeRelease.unmergedPaths)
        let finalSHA = try await setup.repoInfo().commitSHA
        XCTAssertEqual(finalSHA, mainSHA)
    }

    func testLocalGitStageAllHoldsIndexLockThroughAtomicReplacement() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-AtomicIndexLock")
        defer { try? fm.removeItem(at: repoURL) }
        let noteURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        _ = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        let baseBranch = try await setup.repoInfo().branch
        try await setup.createBranch(name: "feature")
        try await setup.switchBranch(name: "feature")
        try "feature\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        _ = try await setup.commitLocal(message: "Feature", authorName: "Tests", authorEmail: "tests@example.com")
        try await setup.switchBranch(name: baseBranch)
        try "main\n".write(to: noteURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let mainSHA = try await setup.commitLocal(message: "Main", authorName: "Tests", authorEmail: "tests@example.com")

        let lockHeld = expectation(description: "stage-all holds the cross-process index lock")
        let releaseLock = DispatchSemaphore(value: 0)
        let guarded = LocalGitService(localURL: repoURL, stageAllAfterIndexLock: {
            lockHeld.fulfill()
            releaseLock.wait()
        })
        let stageTask = Task { try await guarded.stageAll() }
        await fulfillment(of: [lockHeld], timeout: 5)
        let indexLockURL = repoURL.appendingPathComponent(".git/index.lock")
        XCTAssertTrue(fm.fileExists(atPath: indexLockURL.path))

        do {
            try await setup.stageAll()
            XCTFail("A second GitSync.md index writer must not enter the held lock")
        } catch {}
        XCTAssertTrue(
            fm.fileExists(atPath: indexLockURL.path),
            "A failed lock acquisition must never unlink the owning writer's index.lock"
        )

        do {
            _ = try await setup.mergeBranch(
                name: "feature",
                authorName: "Tests",
                authorEmail: "tests@example.com"
            )
            XCTFail("An external merge must not mutate the index while staging owns index.lock")
        } catch LocalGitError.mergeConflictsDetected {
            XCTFail("The external conflict must be rejected before its index is persisted")
        } catch {
            // Expected: libgit2 honors the existing index.lock and fails closed.
        }
        let conflictWhileLocked = try await setup.conflictSession()
        XCTAssertFalse(conflictWhileLocked.isActive)

        releaseLock.signal()
        try await stageTask.value
        let finalConflict = try await setup.conflictSession()
        let finalSHA = try await setup.repoInfo().commitSHA
        XCTAssertFalse(finalConflict.isActive)
        XCTAssertEqual(finalSHA, mainSHA)
        XCTAssertFalse(fm.fileExists(atPath: indexLockURL.path))
    }

    func testLocalGitPullOnlyRollsBackWhenFinalIndexPublicationIsInterrupted() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-PullIndexPublicationFailure")
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-PullIndexPublicationFailure-Origin-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "remote\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let remoteSHA = try await setup.commitLocal(message: "Remote", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        let remoteURL = "file://localhost\(originURL.path)"
        try await setup.setRemoteURL(name: "origin", url: remoteURL)
        let service = LocalGitService(localURL: repoURL, pullOnlyBeforeIndexPublication: {
            throw LocalGitError.commitFailed("injected final index publication failure")
        })

        await XCTAssertThrowsErrorAsync(
            try await service.executePullOnly(pat: "", expectedBranch: "main")
        )

        let finalInfo = try await setup.repoInfo()
        XCTAssertEqual(finalInfo.commitSHA, baseSHA)
        XCTAssertEqual(finalInfo.changeCount, 0)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "base\n")
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".git/index.lock").path))
        XCTAssertEqual(try referenceTargetSHA(repositoryURL: repoURL, name: "refs/heads/main"), baseSHA)
    }

    func testLocalGitPullOnlyPreservesWriteAfterRefCommitAsUpdatedAttention() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-PullFinalCheckoutWrite")
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-PullFinalCheckoutWrite-Origin-\(UUID().uuidString)", isDirectory: true
        )
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "remote\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let remoteSHA = try await setup.commitLocal(message: "Remote", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        let service = LocalGitService(localURL: repoURL, pullOnlyBeforeFinalCheckout: {
            try? "external write\n".write(to: fileURL, atomically: true, encoding: .utf8)
        })

        let execution = try await service.executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(execution.plan.action, .fastForward)
        XCTAssertEqual(execution.pullResult?.newCommitSHA, remoteSHA)
        // The conflicting file keeps its local bytes and is named explicitly
        // (issue #130); other incoming files would still be written.
        XCTAssertEqual(execution.pullResult?.attention, .localEditsKept(paths: ["Note.md"]))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "external write\n")
        let finalInfo = try await setup.repoInfo()
        XCTAssertEqual(finalInfo.commitSHA, remoteSHA)
        XCTAssertGreaterThan(finalInfo.changeCount, 0)
        XCTAssertFalse(fm.fileExists(atPath: repoURL.appendingPathComponent(".git/index.lock").path))
    }

    func testLocalGitCommitAndPushDoesNotRecreateRemoteBranchDeletedAtTransportBoundary() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-DeletedRemoteBranch")
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-DeletedRemoteBranch-Origin-\(UUID().uuidString)", isDirectory: true
        )
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: baseSHA)
        let remoteURL = "file://localhost\(originURL.path)"
        try await setup.setRemoteURL(name: "origin", url: remoteURL)
        try "publish\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let service = LocalGitService(localURL: repoURL, pushBeforeTransport: {
            try? deleteReference(repositoryURL: originURL, name: "refs/heads/main")
        })

        do {
            _ = try await service.commitAndPush(
                message: "Publish",
                authorName: "Tests",
                authorEmail: "tests@example.com",
                pat: "",
                expectedBranch: "main",
                safetyExpectation: PushSafetyExpectation(
                    branch: "main", localCommitSHA: baseSHA, remoteCommitSHA: baseSHA, remoteURL: remoteURL
                )
            )
            XCTFail("A deleted destination branch must never be recreated automatically")
        } catch let saved as LocalCommitSavedNotPushedError {
            XCTAssertNotEqual(saved.commitSHA, baseSHA)
        }

        XCTAssertNil(try referenceTargetSHA(repositoryURL: originURL, name: "refs/heads/main"))
    }

    func testAutomaticCommitDoesNotAdoptBranchAdvancedAfterPlanning() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-PlannedCommitAdvance")
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-PlannedCommitAdvance-Origin-\(UUID().uuidString)", isDirectory: true
        )
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let service = LocalGitService(localURL: repoURL)
        try "base\n".write(to: repoURL.appendingPathComponent("Note.md"), atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        let baseSHA = try await service.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "concurrent\n".write(to: repoURL.appendingPathComponent("Concurrent.md"), atomically: true, encoding: .utf8)
        try await service.stage(path: "Concurrent.md")
        let concurrentSHA = try await service.commitLocal(message: "Concurrent", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: baseSHA)
        try checkoutHeadTree(repoURL: repoURL)
        let remoteURL = "file://localhost\(originURL.path)"
        try await service.setRemoteURL(name: "origin", url: remoteURL)
        let automaticURL = repoURL.appendingPathComponent("Automatic.md")
        try "automatic\n".write(to: automaticURL, atomically: true, encoding: .utf8)
        let repo = RepoConfig(
            repoURL: remoteURL, branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: repoURL.lastPathComponent
        )
        let serialized = SerializedGitRepository(base: service, localURL: repoURL)

        let result = try await serialized.withLease { repository in
            await RepositoryPushRunner().runUnserialized(
                repository: repository, repo: repo, credentials: "", message: nil
            ) { plan in
                XCTAssertEqual(plan.localCommitSHA, baseSHA)
                try setLocalBranchRef(repoURL: repoURL, branch: "main", sha: concurrentSHA)
                try checkoutHeadTree(repoURL: repoURL)
                // Keep the automatic edit fully staged while the other client's
                // commit becomes HEAD, exposing the planning-to-parent window.
                try "automatic\n".write(to: automaticURL, atomically: true, encoding: .utf8)
                try await repository.stage(path: "Automatic.md", oldPath: nil)
            }
        }

        XCTAssertFalse(result.didPush, "A commit must not adopt an unvalidated parent")
        XCTAssertEqual(try referenceTargetSHA(repositoryURL: repoURL, name: "refs/heads/main"), concurrentSHA)
        XCTAssertEqual(try referenceTargetSHA(repositoryURL: originURL, name: "refs/heads/main"), baseSHA)
    }

    func testAutomaticCleanRetryDoesNotPublishBranchAdvancedAfterPlanning() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-PlannedRetryAdvance")
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-PlannedRetryAdvance-Origin-\(UUID().uuidString)", isDirectory: true
        )
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let service = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        let baseSHA = try await service.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "planned\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        let plannedSHA = try await service.commitLocal(message: "Planned", authorName: "Tests", authorEmail: "tests@example.com")
        try "concurrent\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")
        let concurrentSHA = try await service.commitLocal(message: "Concurrent", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: plannedSHA, remoteSHA: baseSHA)
        try checkoutHeadTree(repoURL: repoURL)
        let remoteURL = "file://localhost\(originURL.path)"
        try await service.setRemoteURL(name: "origin", url: remoteURL)
        let repo = RepoConfig(
            repoURL: remoteURL, branch: "main", authorName: "Tests",
            authorEmail: "tests@example.com", vaultFolderName: repoURL.lastPathComponent
        )
        let serialized = SerializedGitRepository(base: service, localURL: repoURL)

        let result = try await serialized.withLease { repository in
            await RepositoryPushRunner().runUnserialized(
                repository: repository, repo: repo, credentials: "", message: nil
            ) { plan in
                XCTAssertEqual(plan.localCommitSHA, plannedSHA)
                XCTAssertEqual(plan.remoteCommitSHA, baseSHA)
                // Model a different Git client committing after validation,
                // including its clean index/worktree, before publication starts.
                try setLocalBranchRef(repoURL: repoURL, branch: "main", sha: concurrentSHA)
                try checkoutHeadTree(repoURL: repoURL)
            }
        }

        XCTAssertFalse(result.didPush, "Publication must retain the validated local OID, not adopt a later HEAD")
        XCTAssertEqual(try referenceTargetSHA(repositoryURL: originURL, name: "refs/heads/main"), baseSHA)
        XCTAssertEqual(try referenceTargetSHA(repositoryURL: repoURL, name: "refs/heads/main"), concurrentSHA)
    }

    func testLocalGitPushCurrentBranchRejectsOriginChangeAtTransportBoundary() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-OriginRace")
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-OriginRace-A-\(UUID().uuidString)", isDirectory: true)
        let replacementURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-OriginRace-B-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fm.removeItem(at: repoURL)
            try? fm.removeItem(at: originURL)
            try? fm.removeItem(at: replacementURL)
        }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "ahead\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let aheadSHA = try await setup.commitLocal(message: "Ahead", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try makeBareOrigin(at: replacementURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: aheadSHA, remoteSHA: baseSHA)
        let remoteURL = "file://localhost\(originURL.path)"
        let replacementRemoteURL = "file://localhost\(replacementURL.path)"
        try await setup.setRemoteURL(name: "origin", url: remoteURL)
        let service = LocalGitService(localURL: repoURL, pushBeforeTransport: {
            try? setRemoteURLDirect(repositoryURL: repoURL, name: "origin", url: replacementRemoteURL)
        })

        await XCTAssertThrowsErrorAsync(
            try await service.pushCurrentBranch(
                pat: "",
                expectedBranch: "main",
                safetyExpectation: PushSafetyExpectation(
                    branch: "main", localCommitSHA: aheadSHA, remoteCommitSHA: baseSHA, remoteURL: remoteURL
                )
            )
        )

        XCTAssertEqual(try referenceTargetSHA(repositoryURL: originURL, name: "refs/heads/main"), baseSHA)
        XCTAssertEqual(try referenceTargetSHA(repositoryURL: replacementURL, name: "refs/heads/main"), baseSHA)
    }

    func testLocalGitCommitAndPushDoesNotOverwriteSameBranchAdvanceAtCommitBoundary() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-CommitTransactionAdvance")
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-CommitTransactionAdvance-Origin-\(UUID().uuidString)", isDirectory: true
        )
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "concurrent\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let concurrentSHA = try await setup.commitLocal(message: "Concurrent", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: baseSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        try "automatic\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let service = LocalGitService(localURL: repoURL, commitBeforeRefTransaction: {
            try? setLocalBranchRef(repoURL: repoURL, branch: "main", sha: concurrentSHA)
        })

        await XCTAssertThrowsErrorAsync(
            try await service.commitAndPush(
                message: "Automatic",
                authorName: "Tests",
                authorEmail: "tests@example.com",
                pat: "",
                expectedBranch: "main"
            )
        )

        XCTAssertEqual(try referenceTargetSHA(repositoryURL: repoURL, name: "refs/heads/main"), concurrentSHA)
        XCTAssertEqual(try referenceTargetSHA(repositoryURL: originURL, name: "refs/heads/main"), baseSHA)
    }

    func testLocalGitCommitAndPushPreservesSameBranchAdvanceAtTransportBoundary() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-CommitBranchAdvance")
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-CommitBranchAdvance-Origin-\(UUID().uuidString)", isDirectory: true
        )
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "concurrent\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let concurrentSHA = try await setup.commitLocal(message: "Concurrent", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: baseSHA)
        try checkoutHeadTree(repoURL: repoURL)
        let remoteURL = "file://localhost\(originURL.path)"
        try await setup.setRemoteURL(name: "origin", url: remoteURL)
        try "automatic\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let service = LocalGitService(localURL: repoURL, pushBeforeTransport: {
            try? setLocalBranchRef(repoURL: repoURL, branch: "main", sha: concurrentSHA)
        })

        do {
            _ = try await service.commitAndPush(
                message: "Automatic",
                authorName: "Tests",
                authorEmail: "tests@example.com",
                pat: "",
                expectedBranch: "main",
                safetyExpectation: PushSafetyExpectation(
                    branch: "main", localCommitSHA: baseSHA, remoteCommitSHA: baseSHA, remoteURL: remoteURL
                )
            )
            XCTFail("A concurrent same-branch advance must stop publication")
        } catch let saved as LocalCommitSavedNotPushedError {
            XCTAssertNotEqual(saved.commitSHA, baseSHA)
            XCTAssertNotEqual(saved.commitSHA, concurrentSHA)
        }

        XCTAssertEqual(try referenceTargetSHA(repositoryURL: repoURL, name: "refs/heads/main"), concurrentSHA)
        XCTAssertEqual(try referenceTargetSHA(repositoryURL: originURL, name: "refs/heads/main"), baseSHA)
    }

    func testLocalGitPushCurrentBranchPreservesSameBranchAdvanceAtTransportBoundary() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-AheadBranchAdvance")
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-AheadBranchAdvance-Origin-\(UUID().uuidString)", isDirectory: true
        )
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "ahead\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let aheadSHA = try await setup.commitLocal(message: "Ahead", authorName: "Tests", authorEmail: "tests@example.com")
        try "concurrent\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let concurrentSHA = try await setup.commitLocal(message: "Concurrent", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: aheadSHA, remoteSHA: baseSHA)
        try checkoutHeadTree(repoURL: repoURL)
        let remoteURL = "file://localhost\(originURL.path)"
        try await setup.setRemoteURL(name: "origin", url: remoteURL)
        let service = LocalGitService(localURL: repoURL, pushBeforeTransport: {
            try? setLocalBranchRef(repoURL: repoURL, branch: "main", sha: concurrentSHA)
        })

        await XCTAssertThrowsErrorAsync(
            try await service.pushCurrentBranch(
                pat: "",
                expectedBranch: "main",
                safetyExpectation: PushSafetyExpectation(
                    branch: "main", localCommitSHA: aheadSHA, remoteCommitSHA: baseSHA, remoteURL: remoteURL
                )
            )
        )

        XCTAssertEqual(try referenceTargetSHA(repositoryURL: repoURL, name: "refs/heads/main"), concurrentSHA)
        XCTAssertEqual(try referenceTargetSHA(repositoryURL: originURL, name: "refs/heads/main"), baseSHA)
    }

    func testLocalGitCommitAndPushCancellationBeforeTransportSavesCommitWithoutPublishing() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-CancelCommitPush")
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-CancelCommitPush-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: baseSHA)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        try "publish\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")

        let beforeTransport = expectation(description: "commit push reached cancellable transport gate")
        let releaseTransport = DispatchSemaphore(value: 0)
        let service = LocalGitService(localURL: repoURL, pushBeforeTransport: {
            beforeTransport.fulfill()
            releaseTransport.wait()
        })
        let push = Task {
            try await service.commitAndPush(
                message: "Publish", authorName: "Tests", authorEmail: "tests@example.com", pat: "", expectedBranch: "main"
            )
        }

        await fulfillment(of: [beforeTransport], timeout: 2)
        push.cancel()
        releaseTransport.signal()
        do {
            _ = try await push.value
            XCTFail("Expected cancellation before remote publication")
        } catch is CancellationError {}

        let localSHA = try await setup.repoInfo().commitSHA
        XCTAssertNotEqual(localSHA, baseSHA, "The locally saved commit remains retryable")
        let plan = try await setup.pullPlan(pat: "")
        XCTAssertEqual(plan.remoteCommitSHA, baseSHA)
        XCTAssertGreaterThan(plan.aheadBy, 0)
    }

    func testLocalGitPushCurrentBranchCancellationBeforeTransportDoesNotPublish() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-CancelAheadPush")
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-CancelAheadPush-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "ahead\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let aheadSHA = try await setup.commitLocal(message: "Ahead", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: aheadSHA, remoteSHA: baseSHA)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")

        let beforeTransport = expectation(description: "ahead push reached cancellable transport gate")
        let releaseTransport = DispatchSemaphore(value: 0)
        let service = LocalGitService(localURL: repoURL, pushBeforeTransport: {
            beforeTransport.fulfill()
            releaseTransport.wait()
        })
        let push = Task { try await service.pushCurrentBranch(pat: "", expectedBranch: "main") }

        await fulfillment(of: [beforeTransport], timeout: 2)
        push.cancel()
        releaseTransport.signal()
        do {
            try await push.value
            XCTFail("Expected cancellation before ahead-branch publication")
        } catch is CancellationError {}

        let plan = try await setup.pullPlan(pat: "")
        XCTAssertEqual(plan.localCommitSHA, aheadSHA)
        XCTAssertEqual(plan.remoteCommitSHA, baseSHA)
        XCTAssertGreaterThan(plan.aheadBy, 0)
    }

    func testLocalGitCommitAndPushRemainsSuccessfulWhenOriginBecomesUnavailableAfterAcceptance() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-PushAccepted")
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-PushAccepted-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: baseSHA)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        let service = LocalGitService(localURL: repoURL, pushAccepted: { try? FileManager.default.removeItem(at: originURL) })
        try "publish\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await service.stage(path: "Note.md")

        let result = try await service.commitAndPush(
            message: "Publish", authorName: "Tests", authorEmail: "tests@example.com", pat: ""
        )

        XCTAssertFalse(result.commitSHA.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: originURL.path), "Hook proves any post-push verification fetch would fail")
    }

    /// Issue #201: a branch pushed from another machine shows up after a
    /// fetch, checks out as a local branch tracking it, and later pulls and
    /// pushes go to that upstream. A dirty tree blocks the checkout, and an
    /// existing local branch of that name is reused instead of duplicated.
    func testCheckoutRemoteOnlyBranchCreatesTrackingBranchThatPullsAndPushes() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("SyncMD-RemoteCheckout-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let seedURL = root.appendingPathComponent("seed", isDirectory: true)
        let originURL = root.appendingPathComponent("origin.git", isDirectory: true)
        try fm.createDirectory(at: seedURL, withIntermediateDirectories: true)
        var seedRepo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&seedRepo, seedURL.path, 0), 0)
        if let seedRepo { git_repository_free(seedRepo) }
        let seed = LocalGitService(localURL: seedURL)
        try "base\n".write(to: seedURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await seed.stage(path: "README.md")
        let baseSHA = try await seed.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: seedURL, headSHA: baseSHA)
        let originRemote = originURL.absoluteString
        let branch = "desktop/feature-x"
        let remoteBranch = "origin/\(branch)"

        func clone(_ name: String, branch: String) async throws -> (LocalGitService, URL) {
            let url = root.appendingPathComponent(name, isDirectory: true)
            let service = LocalGitService(localURL: url)
            _ = try await service.clone(remoteURL: originRemote, pat: "", branch: branch)
            return (service, url)
        }
        func readme(_ url: URL) throws -> String {
            try String(contentsOf: url.appendingPathComponent("README.md"), encoding: .utf8)
        }

        let (phone, phoneURL) = try await clone("phone", branch: "main")

        // Another machine pushes a new branch.
        let (desktop, desktopURL) = try await clone("desktop", branch: "main")
        try "feature\n".write(to: desktopURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await desktop.stage(path: "README.md")
        let featureSHA = try await desktop.commitLocal(message: "Feature", authorName: "Tests", authorEmail: "tests@example.com")
        try await desktop.pushHeadToNewBranch(name: branch, pat: "")

        let beforeFetch = try await phone.listBranches()
        XCTAssertTrue(beforeFetch.remoteOnly.isEmpty)
        try await phone.fetchRemote(pat: "")
        let afterFetch = try await phone.listBranches()
        XCTAssertEqual(afterFetch.remoteOnly.map(\.shortName), [remoteBranch])

        // Uncommitted changes block the checkout and create no branch.
        try "dirty\n".write(to: phoneURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        do {
            try await phone.checkoutRemoteBranch(remoteName: remoteBranch)
            XCTFail("A dirty working tree must block checking out a remote branch")
        } catch LocalGitError.checkoutBlockedByLocalChanges {}
        let blocked = try await phone.listBranches()
        XCTAssertEqual(blocked.local.map(\.shortName), ["main"])
        XCTAssertEqual(try readme(phoneURL), "dirty\n")
        try "base\n".write(to: phoneURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        // Check out: local branch with the same name, tracking the remote.
        let localName = try await phone.checkoutRemoteBranch(remoteName: remoteBranch)
        XCTAssertEqual(localName, branch)
        let checkedOut = try await phone.repoInfo()
        XCTAssertEqual(checkedOut.branch, branch)
        XCTAssertEqual(checkedOut.commitSHA, featureSHA)
        XCTAssertEqual(try readme(phoneURL), "feature\n")
        let inventory = try await phone.listBranches()
        let current = try XCTUnwrap(inventory.local.first(where: \.isCurrent))
        XCTAssertEqual(current.shortName, branch)
        XCTAssertEqual(current.upstreamShortName, remoteBranch)
        XCTAssertEqual(current.aheadBy, 0)
        XCTAssertEqual(current.behindBy, 0)
        XCTAssertTrue(inventory.remoteOnly.isEmpty)

        // Push goes to the upstream branch.
        try "phone\n".write(to: phoneURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await phone.stage(path: "README.md")
        let phoneSHA = try await phone.commitLocal(message: "Phone", authorName: "Tests", authorEmail: "tests@example.com")
        try await phone.pushCurrentBranch(pat: "", expectedBranch: branch)
        let (laptop, laptopURL) = try await clone("laptop", branch: branch)
        let laptopInfo = try await laptop.repoInfo()
        XCTAssertEqual(laptopInfo.commitSHA, phoneSHA)
        XCTAssertEqual(try readme(laptopURL), "phone\n")

        // Pull comes from the upstream branch.
        try "laptop\n".write(to: laptopURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await laptop.stage(path: "README.md")
        let laptopSHA = try await laptop.commitLocal(message: "Laptop", authorName: "Tests", authorEmail: "tests@example.com")
        try await laptop.pushCurrentBranch(pat: "", expectedBranch: branch)
        let pull = try await phone.executePullOnly(pat: "", expectedBranch: branch)
        XCTAssertEqual(pull.plan.action, .fastForward)
        XCTAssertEqual(pull.pullResult?.newCommitSHA, laptopSHA)
        XCTAssertEqual(try readme(phoneURL), "laptop\n")

        // An existing local branch is checked out, not duplicated or moved.
        try await phone.switchBranch(name: "main")
        XCTAssertEqual(try readme(phoneURL), "base\n")
        try await phone.checkoutRemoteBranch(remoteName: remoteBranch)
        let reused = try await phone.repoInfo()
        XCTAssertEqual(reused.branch, branch)
        XCTAssertEqual(reused.commitSHA, laptopSHA)
        let reusedInventory = try await phone.listBranches()
        XCTAssertEqual(reusedInventory.local.map(\.shortName).sorted(), [branch, "main"])
        XCTAssertEqual(try readme(phoneURL), "laptop\n")

        do {
            try await phone.checkoutRemoteBranch(remoteName: "origin/missing")
            XCTFail("A missing remote branch must fail")
        } catch LocalGitError.branchNotFound {}
    }

    /// Issue #541: a merge finished while the remote moved. The push is
    /// rejected, the two-parent merge commit stays, and integrating the new
    /// remote commit neither brings the resolved conflict back nor loses work.
    /// The base holds a Git LFS pointer file when `withLFSPointer` is set.
    private func runResolvedMergeSurvivesRejectedPush(withLFSPointer: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("SyncMD-ResolvedMerge-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let seedURL = root.appendingPathComponent("seed", isDirectory: true)
        let originURL = root.appendingPathComponent("origin.git", isDirectory: true)
        try fm.createDirectory(at: seedURL, withIntermediateDirectories: true)
        var seedRepo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&seedRepo, seedURL.path, 0), 0)
        if let seedRepo { git_repository_free(seedRepo) }
        let seed = LocalGitService(localURL: seedURL)
        try "base\n".write(to: seedURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await seed.stage(path: "README.md")
        if withLFSPointer {
            try "*.bin filter=lfs diff=lfs merge=lfs -text\n".write(to: seedURL.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
            let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: "a", count: 64))\nsize 12\n"
            try pointer.write(to: seedURL.appendingPathComponent("asset.bin"), atomically: true, encoding: .utf8)
            try await seed.stage(path: ".gitattributes")
            try await seed.stage(path: "asset.bin")
        }
        let baseSHA = try await seed.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: seedURL, headSHA: baseSHA)

        func clone(_ name: String) async throws -> (LocalGitService, URL) {
            let url = root.appendingPathComponent(name, isDirectory: true)
            let service = LocalGitService(localURL: url)
            _ = try await service.clone(remoteURL: originURL.absoluteString, pat: "", branch: "main")
            return (service, url)
        }
        func commit(_ service: LocalGitService, _ url: URL, file: String, text: String, message: String) async throws {
            try text.write(to: url.appendingPathComponent(file), atomically: true, encoding: .utf8)
            try await service.stage(path: file)
            _ = try await service.commitLocal(message: message, authorName: "Tests", authorEmail: "tests@example.com")
        }
        func read(_ url: URL, _ file: String) throws -> String {
            try String(contentsOf: url.appendingPathComponent(file), encoding: .utf8)
        }

        let (phone, phoneURL) = try await clone("phone")
        let (desktop, desktopURL) = try await clone("desktop")

        // Both sides edit README.md; the desktop pushes first.
        try await commit(desktop, desktopURL, file: "README.md", text: "desktop\n", message: "Desktop edit")
        try await desktop.pushCurrentBranch(pat: "")
        try await commit(phone, phoneURL, file: "README.md", text: "phone\n", message: "Phone edit")
        let phoneEditSHA = try await phone.repoInfo().commitSHA

        try await phone.fetchRemote(pat: "")
        do {
            _ = try await phone.mergeBranch(name: "origin/main", authorName: "Tests", authorEmail: "tests@example.com")
            XCTFail("Expected conflicts")
        } catch LocalGitError.mergeConflictsDetected {}

        try "resolved\n".write(to: phoneURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await phone.resolveConflict(path: "README.md", strategy: .manual)
        let merge = try await phone.completeMerge(message: "Resolve", authorName: "Tests", authorEmail: "tests@example.com")

        // The remote moves while the user was resolving, so the push is rejected.
        try await commit(desktop, desktopURL, file: "other.md", text: "new remote\n", message: "Desktop other")
        try await desktop.pushCurrentBranch(pat: "")
        do {
            try await phone.pushCurrentBranch(pat: "")
            XCTFail("The push must be rejected: the remote moved")
        } catch {}

        // The merge commit is kept, with both parents.
        let kept = try await phone.repoInfo()
        XCTAssertEqual(kept.commitSHA, merge.newCommitSHA)
        var gitRepo: OpaquePointer?
        defer { if let gitRepo { git_repository_free(gitRepo) } }
        XCTAssertEqual(git_repository_open(&gitRepo, phoneURL.path), 0)
        var oid = git_oid()
        XCTAssertEqual(merge.newCommitSHA.withCString { git_oid_fromstr(&oid, $0) }, 0)
        var mergeCommit: OpaquePointer?
        defer { if let mergeCommit { git_commit_free(mergeCommit) } }
        XCTAssertEqual(git_commit_lookup(&mergeCommit, gitRepo, &oid), 0)
        XCTAssertEqual(git_commit_parentcount(mergeCommit), 2)
        let firstParent = String(cString: git_oid_tostr_s(git_commit_parent_id(mergeCommit, 0)))
        XCTAssertEqual(firstParent, phoneEditSHA)

        // Integrating only the new remote commit raises no conflict.
        try await phone.fetchRemote(pat: "")
        let integrated = try await phone.mergeBranch(name: "origin/main", authorName: "Tests", authorEmail: "tests@example.com")
        XCTAssertNotEqual(integrated.kind, .upToDate)
        let session = try await phone.conflictSession()
        XCTAssertEqual(session, .none)
        XCTAssertEqual(try read(phoneURL, "README.md"), "resolved\n")
        XCTAssertEqual(try read(phoneURL, "other.md"), "new remote\n")
        if withLFSPointer {
            XCTAssertTrue(try read(phoneURL, "asset.bin").hasPrefix("version https://git-lfs.github.com/spec/v1"))
        }

        // The push now goes through without force, and the remote keeps both sides.
        try await phone.pushCurrentBranch(pat: "")
        let (check, checkURL) = try await clone("check")
        let checkInfo = try await check.repoInfo()
        XCTAssertEqual(checkInfo.commitSHA, integrated.newCommitSHA)
        XCTAssertEqual(try read(checkURL, "README.md"), "resolved\n")
        XCTAssertEqual(try read(checkURL, "other.md"), "new remote\n")
    }

    func testResolvedMergeSurvivesRejectedPushAndRemoteMovingMidResolution() async throws {
        try await runResolvedMergeSurvivesRejectedPush(withLFSPointer: false)
    }

    func testResolvedMergeSurvivesRejectedPushWithLFSPointerFiles() async throws {
        try await runResolvedMergeSurvivesRejectedPush(withLFSPointer: true)
    }

    func testLocalGitPushCurrentBranchRemainsSuccessfulWhenOriginBecomesUnavailableAfterAcceptance() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-AheadPushAccepted")
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-AheadPushAccepted-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: repoURL); try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Note.md")
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "ahead\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "Note.md")
        let aheadSHA = try await setup.commitLocal(message: "Ahead", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: baseSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: aheadSHA, remoteSHA: baseSHA)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        let service = LocalGitService(localURL: repoURL, pushAccepted: { try? FileManager.default.removeItem(at: originURL) })

        try await service.pushCurrentBranch(pat: "")

        XCTAssertFalse(fm.fileExists(atPath: originURL.path), "Hook proves accepted push does not depend on a later fetch")
    }

    @MainActor
    func testManualCommitAndMergePathBlocksConflictBeforeStageAll() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.conflictSessionResult = ConflictSession(kind: .revert, unmergedPaths: ["Note.md"])
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]

        await state.commitLocalAndAttemptMerge(repoID: fixture.repoConfig.id, message: "Do not commit conflicts")

        XCTAssertTrue(fixture.repository.stagedPaths.isEmpty)
        XCTAssertEqual(fixture.repository.commitLocalCallCount, 0)
        XCTAssertEqual(fixture.repository.mergeBranchCallCount, 0)
        XCTAssertNotNil(state.lastError)
    }

    @MainActor
    func testRepositoryPushRunnerRejectsMixedIndexAndWorktreeStateThatCannotFullyRestage() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
            statusEntries: [GitStatusEntry(path: "Note.md", indexStatus: .modified, workTreeStatus: .modified)]
        )

        let result = await RepositoryPushRunner().run(
            serialized: SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL),
            repo: fixture.repoConfig, credentials: "pat", message: nil
        )

        guard case .failed(let message) = result else { return XCTFail("Expected fail-closed staging result, got \(result)") }
        XCTAssertTrue(message.localizedCaseInsensitiveContains("stage"))
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testRepositoryPushRunnerFailsClosedWhenBaselineSHAIsUnavailable() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.repoInfoResults = [.failure(LocalGitError.repositoryCorrupted("baseline unavailable"))]

        let result = await RepositoryPushRunner().run(
            serialized: SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL),
            repo: fixture.repoConfig, credentials: "pat", message: nil
        )

        guard case .failed = result else { return XCTFail("Expected baseline read failure, got \(result)") }
        XCTAssertTrue(fixture.repository.stagedPaths.isEmpty)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testRepositoryPushRunnerRejectsWriteArrivingDuringRemoteRevalidation() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )

        let result = await RepositoryPushRunner().runUnserialized(
            repository: fixture.repository,
            repo: fixture.repoConfig,
            credentials: "pat",
            message: nil
        ) { _ in
            fixture.repository.repoInfoResult = LocalRepoInfo(
                branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
                statusEntries: [GitStatusEntry(path: "Note.md", indexStatus: .modified, workTreeStatus: .modified)]
            )
        }

        guard case .failed(let message) = result else { return XCTFail("Expected fail-closed late-write result, got \(result)") }
        XCTAssertTrue(message.localizedCaseInsensitiveContains("stage"))
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testReconciliationCleanAheadRetryRevalidatesConfiguredBranch() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.pullPlanResults = [
            PullPlan(
                action: .upToDate, branch: "main", localCommitSHA: fixture.repoInfo.commitSHA,
                remoteCommitSHA: fixture.repoInfo.commitSHA, hasLocalChanges: false, aheadBy: 0, behindBy: 0
            ),
            PullPlan(
                action: .upToDate, branch: "notes", localCommitSHA: String(repeating: "a", count: 40),
                remoteCommitSHA: String(repeating: "b", count: 40), hasLocalChanges: false, aheadBy: 1, behindBy: 0
            )
        ]

        let result = await RepositoryReconciliationRunner().run(
            serialized: SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL),
            repo: fixture.repoConfig,
            credentials: "pat",
            expectedBranch: "main",
            allowsPull: true,
            allowsPush: true
        )

        XCTAssertEqual(result.outcome, .blocked)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 0)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testAppStatePushOnlyPersistsCommitAndUpdatesGitState() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let pushedSHA = "fedcba9876543210fedcba9876543210fedcba98"
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main",
            commitSHA: fixture.repoInfo.commitSHA,
            changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        fixture.repository.commitAndPushResult = .success(LocalPushResult(commitSHA: pushedSHA))
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]

        let result = await state.pushOnly(repoID: fixture.repoConfig.id, message: "Update from Obsidian")

        XCTAssertEqual(result, .pushed(commitSHA: pushedSHA))
        XCTAssertEqual(fixture.repository.commitAndPushMessages, ["Update from Obsidian"])
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.gitState.commitSHA, pushedSHA)
        let lastSync = try XCTUnwrap(state.repo(id: fixture.repoConfig.id)?.gitState.lastSyncDate)
        XCTAssertEqual(lastSync.timeIntervalSince1970, Date().timeIntervalSince1970, accuracy: 30)
    }

    @MainActor
    func testAppStateSyncRepositoryShortCircuitsWhenPullDiverged() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.pullPlanResult = PullPlan(
            action: .diverged,
            branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA,
            remoteCommitSHA: "1111111111111111111111111111111111111111",
            hasLocalChanges: false,
            aheadBy: 2,
            behindBy: 3
        )
        fixture.repository.commitAndPushResult = .success(LocalPushResult(commitSHA: "deadbeef"))
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]

        let result = await state.syncRepository(repoID: fixture.repoConfig.id)

        XCTAssertEqual(result.outcome, .blocked)
        XCTAssertTrue(
            fixture.repository.commitAndPushMessages.isEmpty,
            "A blocked pull must never attempt a push"
        )
        XCTAssertNil(result.push)
    }

    @MainActor
    func testAppStateSyncRepositoryPushSkipsWhenNoLocalChanges() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        // Default pull plan is up-to-date; default repo info has no changes.
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]

        let result = await state.syncRepository(repoID: fixture.repoConfig.id)

        XCTAssertEqual(result.outcome, .pushSkipped)
        guard case .upToDate = result.pull else {
            return XCTFail("Expected up-to-date pull, got \(String(describing: result.pull))")
        }
        XCTAssertEqual(result.push, .noChanges)
    }

    @MainActor
    func testRepositoryPushRunnerPushesAheadOnlyCleanBranchOnRetry() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.pullPlanResult = PullPlan(
            action: .upToDate, branch: "main",
            localCommitSHA: fixture.repoInfo.commitSHA,
            remoteCommitSHA: String(repeating: "0", count: 40),
            hasLocalChanges: false, aheadBy: 1, behindBy: 0
        )
        let result = await RepositoryPushRunner().run(
            serialized: SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL),
            repo: fixture.repoConfig, credentials: "pat", message: nil
        )
        XCTAssertEqual(result, .pushed(commitSHA: fixture.repoInfo.commitSHA))
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 1)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testRepositoryPushRunnerReportsCommitSavedWhenPushFails() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let savedSHA = String(repeating: "9", count: 40)
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        fixture.repository.commitAndPushPostFailureSHA = savedSHA
        fixture.repository.commitAndPushResult = .failure(LocalGitError.authenticationFailed("offline"))
        let result = await RepositoryPushRunner().run(
            serialized: SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL),
            repo: fixture.repoConfig, credentials: "pat", message: nil
        )
        guard case .commitSavedNotPushed(let sha, let message, _) = result else {
            return XCTFail("Expected saved local commit, got \(result)")
        }
        XCTAssertEqual(sha, savedSHA)
        XCTAssertTrue(message.contains("offline"))
    }

    /// Issue #36 retry shape at the user-facing seam: a Shortcut, x-callback,
    /// or in-app push retry after a failed publication must not report
    /// "nothing to push" while HEAD sits ahead of origin with a clean tree.
    @MainActor
    func testAppStatePushOnlyRetriesStrandedCommitWhenTreeIsClean() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.pullPlanResult = PullPlan(
            action: .upToDate, branch: "main",
            localCommitSHA: fixture.repoInfo.commitSHA,
            remoteCommitSHA: String(repeating: "0", count: 40),
            hasLocalChanges: false, aheadBy: 1, behindBy: 0
        )
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]

        let result = await state.pushOnly(repoID: fixture.repoConfig.id, message: "Retry from Shortcut")

        XCTAssertEqual(result, .pushed(commitSHA: fixture.repoInfo.commitSHA))
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 1)
        XCTAssertTrue(
            fixture.repository.commitAndPushMessages.isEmpty,
            "A clean-tree retry must push the stranded commit, not create a second one"
        )
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.gitState.commitSHA, fixture.repoInfo.commitSHA)
    }

    /// The stranded-commit retry must also fail loudly: when the push of the
    /// already-committed work fails (auth, network), the typed failure has to
    /// reach callers instead of a soft `.noChanges` success misreport.
    @MainActor
    func testRepositoryPushRunnerRetrySurfacesPushFailureInsteadOfNoChanges() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        fixture.repository.pullPlanResult = PullPlan(
            action: .upToDate, branch: "main",
            localCommitSHA: fixture.repoInfo.commitSHA,
            remoteCommitSHA: String(repeating: "0", count: 40),
            hasLocalChanges: false, aheadBy: 1, behindBy: 0
        )
        fixture.repository.pushCurrentBranchResult = .failure(LocalGitError.authenticationFailed("token expired"))

        let result = await RepositoryPushRunner().run(
            serialized: SerializedGitRepository(base: fixture.repository, localURL: fixture.rootURL),
            repo: fixture.repoConfig, credentials: "pat", message: nil
        )

        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 1)
        guard case .authenticationOrTrustRequired(let message, let trustError) = result else {
            return XCTFail("Expected the retry push failure to surface, got \(result)")
        }
        XCTAssertTrue(message.contains("token expired"))
        XCTAssertNil(trustError)
        XCTAssertFalse(result.didPush)
    }

    @MainActor
    func testBackgroundCoordinatorAutoPushRequiresSeparateConsent() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )

        _ = await coordinator.reconcile(repoID: repo.id)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)

        coordinator.setAutomaticallyPushLocalChanges(true)
        let result = await coordinator.reconcile(repoID: repo.id)
        XCTAssertTrue(result.didTransferData)
        XCTAssertEqual(fixture.repository.commitAndPushMessages, ["Update from GitSync.md"])
    }

    @MainActor
    func testBackgroundCoordinatorPushOnlyPublishesWithoutRunningPullCheckout() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        fixture.repository.pullPlanResult = PullPlan(
            action: .upToDate,
            branch: "main",
            localCommitSHA: fixture.repoInfo.commitSHA,
            remoteCommitSHA: fixture.repoInfo.commitSHA,
            hasLocalChanges: true,
            aheadBy: 0,
            behindBy: 0
        )
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        coordinator.setAutomaticallyPullRemoteChanges(false)
        coordinator.setAutomaticallyPushLocalChanges(true)

        let disposition = await coordinator.reconcile(repoID: repo.id)

        guard case .completed(let result) = disposition else { return XCTFail("Expected push-only result") }
        XCTAssertEqual(result.outcome, .pushed)
        XCTAssertNil(result.pull)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 0)
        XCTAssertGreaterThanOrEqual(fixture.repository.pullPlanCallCount, 1, "Push-only must still fetch and validate remote state")
        XCTAssertEqual(fixture.repository.commitAndPushMessages, ["Update from GitSync.md"])
        let safety = try XCTUnwrap(fixture.repository.commitAndPushSafetyExpectations.last ?? nil)
        XCTAssertEqual(safety.branch, "main")
        XCTAssertEqual(safety.remoteCommitSHA, fixture.repoInfo.commitSHA)
    }

    @MainActor
    func testBackgroundCoordinatorPushOnlyBlocksRemoteAheadWithoutPulling() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        fixture.repository.pullPlanResult = PullPlan(
            action: .blockedByLocalChanges,
            branch: "main",
            localCommitSHA: fixture.repoInfo.commitSHA,
            remoteCommitSHA: String(repeating: "8", count: 40),
            hasLocalChanges: true,
            aheadBy: 0,
            behindBy: 1
        )
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        coordinator.setAutomaticallyPullRemoteChanges(false)
        coordinator.setAutomaticallyPushLocalChanges(true)

        let disposition = await coordinator.reconcile(repoID: repo.id)

        guard case .completed(let result) = disposition else { return XCTFail("Expected blocked push-only result") }
        XCTAssertEqual(result.outcome, .blocked)
        XCTAssertNil(result.pull)
        XCTAssertEqual(result.message, RepositoryReconciliationRunner.pullIsOffMessage)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 0)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 0)
    }

    @MainActor
    func testBackgroundCoordinatorRunsNoGitOperationWhenPullAndPushAreOff() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        coordinator.setAutomaticallyPullRemoteChanges(false)
        coordinator.setAutomaticallyPushLocalChanges(false)

        let disposition = await coordinator.reconcile(repoID: repo.id)

        XCTAssertEqual(disposition, .ignored)
        XCTAssertEqual(fixture.repository.executePullOnlyCallCount, 0)
        XCTAssertEqual(fixture.repository.pullPlanCallCount, 0)
        XCTAssertTrue(fixture.repository.stagedPaths.isEmpty)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testRevokingAutomaticPullConsentCancelsCapturedPullFlight() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let gate = AsyncGate()
        fixture.repository.executePullOnlyGate = gate
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )

        let flight = Task { @MainActor in await coordinator.reconcile(repoID: repo.id) }
        await waitUntil { fixture.repository.executePullOnlyCallCount == 1 }
        coordinator.setAutomaticallyPullRemoteChanges(false)
        await gate.open()

        let disposition = await flight.value
        guard case .deferred(let message) = disposition else {
            return XCTFail("Revoked pull consent must defer the captured flight, got \(disposition)")
        }
        XCTAssertTrue(message.localizedCaseInsensitiveContains("cancel"))
        XCTAssertEqual(provider.repo.assist.health, .never)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testRevokingAutomaticPushConsentCancelsCapturedPublishingFlight() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        let commitGate = AsyncGate()
        let commitStarted = expectation(description: "automatic publishing reached commit boundary")
        fixture.repository.commitAndPushGate = commitGate
        fixture.repository.commitAndPushStarted = { commitStarted.fulfill() }
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        coordinator.setAutomaticallyPushLocalChanges(true)

        let flight = Task { await coordinator.reconcile(repoID: repo.id) }
        // A hang guard, not a speed check: on a cold CI simulator the fixture
        // can take several seconds to reach the commit boundary.
        await fulfillment(of: [commitStarted], timeout: 10)
        coordinator.setAutomaticallyPushLocalChanges(false)
        await commitGate.open()
        let result = await flight.value

        guard case .deferred(let message) = result else {
            return XCTFail("Revoked consent must defer the cancelled flight, got \(result)")
        }
        XCTAssertTrue(message.localizedCaseInsensitiveContains("cancel"))
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testBackgroundCoordinatorBlocksRemoteAheadDirtyTreeWithoutPush() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        fixture.repository.pullPlanResult = PullPlan(
            action: .blockedByLocalChanges, branch: "main",
            localCommitSHA: fixture.repoInfo.commitSHA,
            remoteCommitSHA: String(repeating: "8", count: 40),
            hasLocalChanges: true, aheadBy: 0, behindBy: 1
        )
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        coordinator.setAutomaticallyPushLocalChanges(true)

        let result = await coordinator.reconcile(repoID: repo.id)
        guard case .completed(let reconciliation) = result else { return XCTFail("Expected result") }
        XCTAssertEqual(reconciliation.outcome, .blocked)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 0)
    }

    @MainActor
    func testBackgroundCoordinatorDivergenceNeverMutatesRepository() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        fixture.repository.pullPlanResult = PullPlan(
            action: .diverged, branch: "main",
            localCommitSHA: fixture.repoInfo.commitSHA,
            remoteCommitSHA: String(repeating: "7", count: 40),
            hasLocalChanges: true, aheadBy: 1, behindBy: 1
        )
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        coordinator.setAutomaticallyPushLocalChanges(true)

        let result = await coordinator.reconcile(repoID: repo.id)
        guard case .completed(let reconciliation) = result else { return XCTFail("Expected result") }
        XCTAssertEqual(reconciliation.outcome, .blocked)
        XCTAssertTrue(fixture.repository.stagedPaths.isEmpty)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 0)
    }

    @MainActor
    func testBackgroundCoordinatorRevalidatesRemoteAfterStagingBeforeCommit() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        let equal = PullPlan(
            action: .upToDate, branch: "main",
            localCommitSHA: fixture.repoInfo.commitSHA, remoteCommitSHA: fixture.repoInfo.commitSHA,
            hasLocalChanges: true, aheadBy: 0, behindBy: 0
        )
        let advanced = PullPlan(
            action: .blockedByLocalChanges, branch: "main",
            localCommitSHA: fixture.repoInfo.commitSHA, remoteCommitSHA: String(repeating: "6", count: 40),
            hasLocalChanges: true, aheadBy: 0, behindBy: 1
        )
        fixture.repository.pullPlanResults = [equal, advanced, advanced]
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        coordinator.setAutomaticallyPushLocalChanges(true)

        let result = await coordinator.reconcile(repoID: repo.id)
        guard case .completed(let reconciliation) = result else { return XCTFail("Expected result") }
        XCTAssertEqual(reconciliation.outcome, .blocked)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
        XCTAssertEqual(fixture.repository.pushCurrentBranchCallCount, 0)
        XCTAssertEqual(fixture.repository.pullPlanCallCount, 3, "One retry pull, then it stops")
        XCTAssertEqual(reconciliation.pull, .blockedByLocalChanges(branch: "main"))
        XCTAssertEqual(provider.repo.assist.health.attention, .localChanges)
    }

    // MARK: Issue #518: Background Sync stuck on an old warning

    private static func plan(_ action: PullPlanAction, local: String, remote: String, ahead: Int = 0, behind: Int = 0,
                             localChanges: Bool = false) -> PullPlan {
        PullPlan(action: action, branch: "main", localCommitSHA: local, remoteCommitSHA: remote,
                 hasLocalChanges: localChanges, aheadBy: ahead, behindBy: behind)
    }

    @MainActor
    private func reconcilePullAndPush(
        plans: (String, String) -> [PullPlan]
    ) async throws -> (RepositoryReconciliationResult, FakeAssistRepositoryProvider, FakeGitRepository, String) {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let old = fixture.repoInfo.commitSHA
        let new = String(repeating: "6", count: 40)
        fixture.repository.pullPlanResults = plans(old, new)
        fixture.repository.pullResult = .success(LocalPullResult(updated: true, newCommitSHA: new))
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider, conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        coordinator.setAutomaticallyPushLocalChanges(true)
        guard case .completed(let result) = await coordinator.reconcile(repoID: repo.id) else {
            throw LocalGitError.notCloned
        }
        return (result, provider, fixture.repository, new)
    }

    @MainActor
    func testRemoteAdvancingDuringCleanSyncPullsAgainWithoutAttention() async throws {
        let (result, provider, repository, new) = try await reconcilePullAndPush { old, new in [
            Self.plan(.upToDate, local: old, remote: old),
            Self.plan(.fastForward, local: old, remote: new, behind: 1), // push check: remote moved
            Self.plan(.fastForward, local: old, remote: new, behind: 1), // retry pull
            Self.plan(.upToDate, local: new, remote: new),
        ] }

        XCTAssertEqual(result.outcome, .pulled)
        XCTAssertEqual(result.finalLocalCommitSHA, new)
        XCTAssertEqual(repository.executePullOnlyCallCount, 2)
        XCTAssertEqual(provider.repo.assist.health.kind, .updated)
        XCTAssertNil(provider.repo.assist.health.message)
    }

    @MainActor
    func testRemoteAdvancingTwiceStopsAfterOneRetryAndKeepsPulledCommit() async throws {
        let (result, _, repository, new) = try await reconcilePullAndPush { old, new in [
            Self.plan(.upToDate, local: old, remote: old),
            Self.plan(.fastForward, local: old, remote: new, behind: 1),
            Self.plan(.fastForward, local: old, remote: new, behind: 1),
            Self.plan(.fastForward, local: new, remote: String(repeating: "7", count: 40), behind: 1),
        ] }

        XCTAssertEqual(result.outcome, .blocked)
        XCTAssertEqual(result.finalLocalCommitSHA, new)
        XCTAssertTrue(result.didTransferData)
        XCTAssertEqual(repository.executePullOnlyCallCount, 2, "Never loops")
    }

    @MainActor
    func testDivergedHistoryDuringPushCheckStillStopsWithoutRetry() async throws {
        let (result, provider, repository, _) = try await reconcilePullAndPush { old, new in [
            Self.plan(.upToDate, local: old, remote: old, ahead: 1),
            Self.plan(.diverged, local: old, remote: new, ahead: 1, behind: 1),
        ] }

        XCTAssertEqual(result.outcome, .blocked)
        XCTAssertEqual(repository.executePullOnlyCallCount, 1)
        XCTAssertEqual(repository.pushCurrentBranchCallCount, 0)
        XCTAssertEqual(provider.repo.assist.health.kind, .attention)
    }

    @MainActor
    func testPushTimeoutIsRecordedBeforeGitWorkUnwinds() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(enabled: true, selectedBranch: "main")
        let gate = AsyncGate()
        fixture.repository.executePullOnlyGate = gate
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let attempt = Date(timeIntervalSince1970: 1_800_000_000)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider, conditionsProvider: PermissiveBackgroundSyncConditions(), now: { attempt }
        )

        let push = Task { @MainActor in await coordinator.reconcilePush(repoIDs: [repo.id], hintID: "slow") }
        await waitUntil { fixture.repository.executePullOnlyCallCount == 1 }
        coordinator.cancelPush(hintID: "slow")

        XCTAssertEqual(provider.repo.assist.health.kind, .deferred, "Not \"Waiting for first wake\" any more")
        XCTAssertEqual(provider.repo.assist.health.message, BackgroundSyncCoordinator.ranOutOfTimeMessage)
        XCTAssertEqual(provider.repo.assist.health.lastAttemptDate, attempt)
        await gate.open()
        _ = await push.value
        XCTAssertEqual(provider.repo.assist.health.message, BackgroundSyncCoordinator.ranOutOfTimeMessage)
    }

    @MainActor
    func testTimeoutKeepsWarningThatStillNeedsThePerson() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(
            enabled: true, selectedBranch: "main",
            health: .init(kind: .attention, attention: .diverged, message: "diverged")
        )
        let gate = AsyncGate()
        fixture.repository.executePullOnlyGate = gate
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: fixture.repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider, conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        let run = Task { @MainActor in await coordinator.reconcileProcessing() }
        await waitUntil { fixture.repository.executePullOnlyCallCount == 1 }
        coordinator.cancelProcessingReconciliation()
        await gate.open()
        _ = await run.value

        XCTAssertEqual(provider.repo.assist.health.attention, .diverged)
        XCTAssertEqual(provider.repo.assist.health.message, "diverged")
        XCTAssertNotNil(provider.repo.assist.health.lastAttemptDate)
    }

    @MainActor
    func testManualPullClearsOldBackgroundWarningButNotUnpushedCommit() async throws {
        for (attention, clears) in [(RepoAssistAttention.failed, true), (.localChanges, true), (.unpushedCommit, false)] {
            let fixture = try GitFixtureFactory.make(state: .clean)
            defer { fixture.cleanup() }
            var repo = fixture.repoConfig
            let oldAttempt = Date(timeIntervalSince1970: 1_700_000_000)
            repo.assist = RepoAssistSettings(
                enabled: true, selectedBranch: "main",
                health: .init(kind: .attention, attention: attention, message: "old", lastAttemptDate: oldAttempt)
            )
            let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
            state.repos = [repo]

            let result = await state.pullOnly(repoID: repo.id, showsProgressDelay: false)

            XCTAssertTrue(result.completedWithoutAttention)
            let health = try XCTUnwrap(state.repo(id: repo.id)).assist.health
            XCTAssertEqual(health.kind, clears ? .upToDate : .attention, "\(attention)")
            XCTAssertEqual(health.message, clears ? nil : "old")
            XCTAssertEqual(health.lastAttemptDate, oldAttempt, "Still the last background attempt")
        }
    }

    @MainActor
    func testBlockedManualPullKeepsBackgroundWarning() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.assist = RepoAssistSettings(
            enabled: true, selectedBranch: "main",
            health: .init(kind: .attention, attention: .diverged, message: "old")
        )
        fixture.repository.pullPlanResult = Self.plan(
            .diverged, local: fixture.repoInfo.commitSHA, remote: String(repeating: "6", count: 40), ahead: 1, behind: 1
        )
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [repo]

        _ = await state.pullOnly(repoID: repo.id, showsProgressDelay: false)

        XCTAssertEqual(state.repo(id: repo.id)?.assist.health.attention, .diverged)
    }

    @MainActor
    func testAppStateSyncRepositoryEnforcesConfiguredBranchBeforePush() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        var repo = fixture.repoConfig
        repo.branch = "notes"
        fixture.repository.pullPlanResult = PullPlan(
            action: .upToDate, branch: "main", localCommitSHA: fixture.repoInfo.commitSHA,
            remoteCommitSHA: fixture.repoInfo.commitSHA, hasLocalChanges: true, aheadBy: 0, behindBy: 0
        )
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main", commitSHA: fixture.repoInfo.commitSHA, changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [repo]

        let result = await state.syncRepository(repoID: repo.id)

        XCTAssertEqual(result.outcome, .blocked)
        guard case .wrongBranch(let expected, let actual) = result.pull else { return XCTFail("Expected wrong-branch pull result") }
        XCTAssertEqual(expected, "notes")
        XCTAssertEqual(actual, "main")
        XCTAssertTrue(fixture.repository.stagedPaths.isEmpty)
        XCTAssertTrue(fixture.repository.commitAndPushMessages.isEmpty)
    }

    @MainActor
    func testAppStateSyncRepositoryPushesAfterCleanPull() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let pushedSHA = "1234567890abcdef1234567890abcdef12345678"
        fixture.repository.repoInfoResult = LocalRepoInfo(
            branch: "main",
            commitSHA: fixture.repoInfo.commitSHA,
            changeCount: 1,
            statusEntries: [Self.stagedEntry()]
        )
        fixture.repository.commitAndPushResult = .success(LocalPushResult(commitSHA: pushedSHA))
        let plannedIdentity = GitRemoteIdentity(
            fetchURL: fixture.repoConfig.repoURL + ".git",
            pushURL: fixture.repoConfig.repoURL + ".git"
        )
        fixture.repository.pullPlanResult = PullPlan(
            action: .upToDate,
            branch: "main",
            localCommitSHA: fixture.repoInfo.commitSHA,
            remoteCommitSHA: fixture.repoInfo.commitSHA,
            hasLocalChanges: true,
            aheadBy: 0,
            behindBy: 0,
            remoteIdentity: plannedIdentity
        )
        let state = AppState(gitRepositoryFactory: { _ in fixture.repository }, loadPersistedState: false)
        state.repos = [fixture.repoConfig]

        let result = await state.syncRepository(repoID: fixture.repoConfig.id, message: "Update from Obsidian")

        XCTAssertEqual(result.outcome, .synced)
        XCTAssertEqual(result.push, .pushed(commitSHA: pushedSHA))
        XCTAssertEqual(fixture.repository.commitAndPushMessages, ["Update from Obsidian"])
        XCTAssertEqual(
            fixture.repository.commitAndPushSafetyExpectations,
            [PushSafetyExpectation(
                branch: "main",
                localCommitSHA: fixture.repoInfo.commitSHA,
                remoteCommitSHA: fixture.repoInfo.commitSHA,
                remoteIdentity: plannedIdentity
            )]
        )
        XCTAssertEqual(state.repo(id: fixture.repoConfig.id)?.gitState.commitSHA, pushedSHA)
    }

}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected error", file: file, line: line)
    } catch {}
}

@MainActor
private final class FakeForegroundBackgroundTime: ForegroundBackgroundTimeProviding {
    private(set) var beginCount = 0
    private(set) var endCount = 0
    var timeRemaining: TimeInterval = 0
    private var expiration: (@MainActor () -> Void)?
    func begin(name: String, onExpiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier {
        beginCount += 1
        expiration = onExpiration
        return UIBackgroundTaskIdentifier(rawValue: beginCount)
    }
    func end(_ identifier: UIBackgroundTaskIdentifier) { endCount += 1 }
    func expire() { expiration?() }
}

@MainActor
private final class RecordingBackgroundProcessingScheduler: PremiumBackgroundProcessingScheduling {
    private(set) var registerCount = 0
    private(set) var scheduleCount = 0
    private(set) var cancelCount = 0
    private var handler: (@MainActor (any PremiumBackgroundProcessingTask) -> Void)?

    func register(handler: @escaping @MainActor (any PremiumBackgroundProcessingTask) -> Void) {
        registerCount += 1
        self.handler = handler
    }
    func schedule() { scheduleCount += 1 }
    func cancel() { cancelCount += 1 }
    func invoke(_ task: any PremiumBackgroundProcessingTask) { handler?(task) }
}

private func pushSyncWakePayload(
    repository: String = "owner/vault",
    branch: String = "main",
    hint: String = "event-1234"
) -> [AnyHashable: Any] {
    [
        "aps": [
            "alert": ["title": repository, "body": "Update available"],
            "content-available": 1,
        ],
        "repo": repository,
        "branch": branch,
        "head": String(repeating: "a", count: 40),
        "hint": hint,
    ]
}

@MainActor
private final class BackgroundTaskCompletionRecorder {
    private(set) var values: [Bool] = []
    var onComplete: ((Bool) -> Void)?
    func record(_ value: Bool) {
        values.append(value)
        onComplete?(value)
    }
}

@MainActor
private final class RecordingBackgroundProcessingTask: PremiumBackgroundProcessingTask {
    var expirationHandler: (() -> Void)?
    let recorder: BackgroundTaskCompletionRecorder
    var completion: Bool? { recorder.values.last }
    init(recorder: BackgroundTaskCompletionRecorder) { self.recorder = recorder }
    convenience init() { self.init(recorder: BackgroundTaskCompletionRecorder()) }
    func complete(success: Bool) { recorder.record(success) }
}

@MainActor
private struct PremiumRuntimeTestHarness {
    static let appVersion = "3.0.8"
    let runtime: PremiumRuntime
    let provider: FakeAssistRepositoryProvider
    let repository: FakeGitRepository
    let defaultsSuite: String

    static func make(
        defaultsSuite: String = "premium-runtime-\(UUID().uuidString)",
        repo existingRepo: RepoConfig? = nil,
        assistFeatureIsEnabled: Bool = true,
        backgroundScheduler: any PremiumBackgroundProcessingScheduling,
        appVersion: String = PremiumRuntimeTestHarness.appVersion
    ) async -> PremiumRuntimeTestHarness {
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        var repo = existingRepo ?? RepoConfig(repoURL: "owner/repo", branch: "main", authorName: "One", authorEmail: "one@example.com", vaultFolderName: "one")
        if existingRepo == nil {
            repo.assist = RepoAssistSettings(enabled: true, channel: "channel_12345678", selectedBranch: "main")
        }
        let repository = FakeGitRepository(
            repoInfoResult: LocalRepoInfo(
                branch: "main", commitSHA: String(repeating: "1", count: 40), changeCount: 0
            )
        )
        let provider = FakeAssistRepositoryProvider(repo: repo, repository: repository)
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: provider,
            conditionsProvider: PermissiveBackgroundSyncConditions()
        )
        let runtime = PremiumRuntime(
            coordinator: coordinator,
            repositoryProvider: provider,
            backgroundScheduler: backgroundScheduler,
            assistFeatureIsEnabled: { assistFeatureIsEnabled },
            defaults: defaults,
            appVersion: appVersion
        )
        return PremiumRuntimeTestHarness(
            runtime: runtime,
            provider: provider,
            repository: repository,
            defaultsSuite: defaultsSuite
        )
    }

    func cleanup() {
        UserDefaults.standard.removePersistentDomain(forName: defaultsSuite)
    }
}

private actor FakeAssistConditions: BackgroundSyncConditionsProviding {
    private var value: BackgroundSyncConditions
    init(_ value: BackgroundSyncConditions) { self.value = value }
    func current() async -> BackgroundSyncConditions { value }
    func set(_ value: BackgroundSyncConditions) { self.value = value }
}

@MainActor
private final class FakeAssistRepositoryProvider: AssistRepositoryProviding {
    var repos: [RepoConfig]
    /// Ordered activity lifecycle notifications: `true` = didBegin, `false` = didFinish.
    private(set) var backgroundSyncActivityEvents: [(repoID: UUID, began: Bool)] = []
    private var configurationChangeHandler: (@MainActor @Sendable () -> Void)?
    private var inventoryChangeHandler: (@MainActor @Sendable () -> Void)?
    var repo: RepoConfig {
        get { repos[0] }
        set { repos[0] = newValue }
    }
    let repository: any GitRepositoryProtocol
    private let repositoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("assist-provider-\(UUID().uuidString)")
    init(repo: RepoConfig, repository: any GitRepositoryProtocol) {
        self.repos = [repo]
        self.repository = repository
    }
    init(repos: [RepoConfig], repository: any GitRepositoryProtocol) {
        self.repos = repos
        self.repository = repository
    }
    func assistRepositories() -> [RepoConfig] { repos }
    func assistRepository(id: UUID) -> RepoConfig? { repos.first { $0.id == id } }
    func assistRepositoryInstance(id: UUID) throws -> SerializedGitRepository {
        SerializedGitRepository(base: repository, localURL: repositoryURL)
    }
    func assistCredentials(for repo: RepoConfig) -> String { "" }
    func recordAssist(result: RepositoryReconciliationResult?, health: RepoAssistHealth, repoID: UUID) {
        guard let index = repos.firstIndex(where: { $0.id == repoID }) else { return }
        if let sha = result?.finalLocalCommitSHA { repos[index].gitState.commitSHA = sha }
        repos[index].assist.health = health
    }
    func updateAssistSettings(repoID: UUID, _ settings: RepoAssistSettings) {
        guard let index = repos.firstIndex(where: { $0.id == repoID }) else { return }
        repos[index].assist = settings
    }
    func setAssistConfigurationChangeHandler(_ handler: (@MainActor @Sendable () -> Void)?) {
        configurationChangeHandler = handler
    }
    func setAssistInventoryChangeHandler(_ handler: (@MainActor @Sendable () -> Void)?) {
        inventoryChangeHandler = handler
    }
    func backgroundSyncDidBegin(repoID: UUID) {
        backgroundSyncActivityEvents.append((repoID, true))
    }
    func backgroundSyncDidFinish(repoID: UUID) {
        backgroundSyncActivityEvents.append((repoID, false))
    }
    func triggerConfigurationChange() { configurationChangeHandler?() }
    func triggerInventoryChange() { inventoryChangeHandler?() }
    func addRepository(_ repo: RepoConfig) {
        repos.append(repo)
        inventoryChangeHandler?()
    }
    func removeRepository(id: UUID) {
        repos.removeAll { $0.id == id }
        inventoryChangeHandler?()
    }
}

private func makeLFSLockingRepo(attributes: String = "") throws -> URL {
    let fm = FileManager.default
    let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSLocking-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
    try """
    [remote "origin"]
        url = https://git.example.com/team/vault.git
    """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
    if !attributes.isEmpty {
        try attributes.write(to: repoURL.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
    }
    return repoURL
}

private final class MockGitLFSTransport: GitLFSHTTPTransport, @unchecked Sendable {
    typealias Handler = (URLRequest, Data?) async throws -> (Data, Int)
    typealias HeadersHandler = (URLRequest, Data?) async throws -> (Data, Int, [String: String])

    private let handler: HeadersHandler

    init(handler: @escaping Handler) {
        self.handler = { request, body in
            let (data, status) = try await handler(request, body)
            return (data, status, [:])
        }
    }

    init(headersHandler: @escaping HeadersHandler) {
        self.handler = headersHandler
    }

    func response(for request: URLRequest, body: Data?) async throws -> (Data, HTTPURLResponse) {
        let (data, statusCode, headers) = try await handler(request, body)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: headers
        )!
        return (data, response)
    }
}

private final class MockGitLFSSSHAuthenticator: GitLFSSSHAuthenticator, @unchecked Sendable {
    typealias Handler = (GitLFSSSHAuthRequest, GitRemoteCredentials) async throws -> GitLFSAccess

    private let handler: Handler
    private(set) var requests: [GitLFSSSHAuthRequest] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func authenticate(request: GitLFSSSHAuthRequest, credentials: GitRemoteCredentials) async throws -> GitLFSAccess {
        requests.append(request)
        return try await handler(request, credentials)
    }
}

private func makeTemporaryGitRepository(prefix: String) throws -> URL {
    let fm = FileManager.default
    let repoURL = fm.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)

    var repo: OpaquePointer?
    let code = git_repository_init(&repo, repoURL.path, 0)
    if let repo { git_repository_free(repo) }
    guard code == 0 else {
        throw NSError(domain: "SyncMDTests.GitRepositoryInit", code: Int(code))
    }
    return repoURL
}

private func makeBareOrigin(at originURL: URL, copyingObjectsFrom sourceURL: URL, headSHA: String) throws {
    var origin: OpaquePointer?
    XCTAssertEqual(git_repository_init(&origin, originURL.path, 1), 0)
    if let origin { git_repository_free(origin) }
    let sourceObjects = sourceURL.appendingPathComponent(".git/objects", isDirectory: true)
    let targetObjects = originURL.appendingPathComponent("objects", isDirectory: true)
    try FileManager.default.removeItem(at: targetObjects)
    try FileManager.default.copyItem(at: sourceObjects, to: targetObjects)
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    XCTAssertEqual(git_repository_open(&repo, originURL.path), 0)
    var oid = git_oid()
    XCTAssertEqual(headSHA.withCString { git_oid_fromstr(&oid, $0) }, 0)
    var ref: OpaquePointer?
    defer { if let ref { git_reference_free(ref) } }
    XCTAssertEqual(git_reference_create(&ref, repo, "refs/heads/main", &oid, 1, "test origin"), 0)
    XCTAssertEqual(git_repository_set_head(repo, "refs/heads/main"), 0)
}

private func setLocalAndRemoteTrackingRefs(repoURL: URL, localSHA: String, remoteSHA: String) throws {
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    XCTAssertEqual(git_repository_open(&repo, repoURL.path), 0)
    var localOID = git_oid(), remoteOID = git_oid()
    XCTAssertEqual(localSHA.withCString { git_oid_fromstr(&localOID, $0) }, 0)
    XCTAssertEqual(remoteSHA.withCString { git_oid_fromstr(&remoteOID, $0) }, 0)
    var localRef: OpaquePointer?, remoteRef: OpaquePointer?
    defer {
        if let localRef { git_reference_free(localRef) }
        if let remoteRef { git_reference_free(remoteRef) }
    }
    XCTAssertEqual(git_reference_create(&localRef, repo, "refs/heads/main", &localOID, 1, "test reset"), 0)
    XCTAssertEqual(git_reference_create(&remoteRef, repo, "refs/remotes/origin/main", &remoteOID, 1, "test remote"), 0)
    XCTAssertEqual(git_repository_set_head(repo, "refs/heads/main"), 0)
}

private func setLocalBranchRef(repoURL: URL, branch: String, sha: String) throws {
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    guard git_repository_open(&repo, repoURL.path) == 0 else {
        throw LocalGitError.repositoryCorrupted("Test could not open repository")
    }
    var oid = git_oid()
    guard sha.withCString({ git_oid_fromstr(&oid, $0) }) == 0 else {
        throw LocalGitError.repositoryCorrupted("Test could not parse branch OID")
    }
    var ref: OpaquePointer?
    defer { if let ref { git_reference_free(ref) } }
    guard git_reference_create(&ref, repo, "refs/heads/\(branch)", &oid, 1, "test concurrent ref update") == 0 else {
        throw LocalGitError.repositoryCorrupted("Test could not advance branch")
    }
}

private func referenceTargetSHA(repositoryURL: URL, name: String) throws -> String? {
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    guard git_repository_open(&repo, repositoryURL.path) == 0 else {
        throw LocalGitError.repositoryCorrupted("Test could not open repository")
    }
    var ref: OpaquePointer?
    defer { if let ref { git_reference_free(ref) } }
    let code = git_reference_lookup(&ref, repo, name)
    if code == GIT_ENOTFOUND.rawValue { return nil }
    guard code == 0, let oid = git_reference_target(ref), let raw = git_oid_tostr_s(oid) else {
        throw LocalGitError.repositoryCorrupted("Test could not read reference target")
    }
    return String(cString: raw)
}

private func deleteReference(repositoryURL: URL, name: String) throws {
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    guard git_repository_open(&repo, repositoryURL.path) == 0 else {
        throw LocalGitError.repositoryCorrupted("Test could not open repository")
    }
    var ref: OpaquePointer?
    defer { if let ref { git_reference_free(ref) } }
    let lookup = git_reference_lookup(&ref, repo, name)
    if lookup == GIT_ENOTFOUND.rawValue { return }
    guard lookup == 0, git_reference_delete(ref) == 0 else {
        throw LocalGitError.repositoryCorrupted("Test could not delete reference")
    }
}

private func setRemoteURLDirect(repositoryURL: URL, name: String, url: String) throws {
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    guard git_repository_open(&repo, repositoryURL.path) == 0,
          git_remote_set_url(repo, name, url) == 0 else {
        throw LocalGitError.repositoryCorrupted("Test could not change origin URL")
    }
}

private func checkoutHeadTree(repoURL: URL) throws {
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    XCTAssertEqual(git_repository_open(&repo, repoURL.path), 0)
    var head: OpaquePointer?, commit: OpaquePointer?, tree: OpaquePointer?
    defer {
        if let head { git_reference_free(head) }
        if let commit { git_commit_free(commit) }
        if let tree { git_tree_free(tree) }
    }
    XCTAssertEqual(git_repository_head(&head, repo), 0)
    guard let oid = git_reference_target(head) else { throw LocalGitError.repositoryCorrupted("HEAD missing") }
    var copy = oid.pointee
    XCTAssertEqual(git_commit_lookup(&commit, repo, &copy), 0)
    XCTAssertEqual(git_commit_tree(&tree, commit), 0)
    var options = git_checkout_options()
    XCTAssertEqual(git_checkout_options_init(&options, UInt32(GIT_CHECKOUT_OPTIONS_VERSION)), 0)
    options.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue
    XCTAssertEqual(git_checkout_tree(repo, tree, &options), 0)
    var index: OpaquePointer?
    defer { if let index { git_index_free(index) } }
    XCTAssertEqual(git_repository_index(&index, repo), 0)
    XCTAssertEqual(git_index_read_tree(index, tree), 0)
    XCTAssertEqual(git_index_write(index), 0)
}

private func stagePathBypassingLocalGitService(repoURL: URL, path: String) throws {
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    XCTAssertEqual(git_repository_open(&repo, repoURL.path), 0)

    var index: OpaquePointer?
    defer { if let index { git_index_free(index) } }
    XCTAssertEqual(git_repository_index(&index, repo), 0)
    XCTAssertEqual(path.withCString { git_index_add_bypath(index, $0) }, 0)
    XCTAssertEqual(git_index_write(index), 0)
}

private func lfsObjectURL(repoURL: URL, pointer: GitLFSPointer) -> URL {
    repoURL
        .appendingPathComponent(".git/lfs/objects", isDirectory: true)
        .appendingPathComponent(String(pointer.oid.prefix(2)), isDirectory: true)
        .appendingPathComponent(String(pointer.oid.dropFirst(2).prefix(2)), isDirectory: true)
        .appendingPathComponent(pointer.oid)
}

private func headBlobString(repoURL: URL, path: String) throws -> String {
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    XCTAssertEqual(git_repository_open(&repo, repoURL.path), 0)

    var head: OpaquePointer?
    defer { if let head { git_reference_free(head) } }
    XCTAssertEqual(git_repository_head(&head, repo), 0)

    guard let headOID = git_reference_target(head) else {
        throw LocalGitError.repositoryCorrupted("HEAD missing")
    }

    var oid = headOID.pointee
    var commit: OpaquePointer?
    defer { if let commit { git_commit_free(commit) } }
    XCTAssertEqual(git_commit_lookup(&commit, repo, &oid), 0)

    var tree: OpaquePointer?
    defer { if let tree { git_tree_free(tree) } }
    XCTAssertEqual(git_commit_tree(&tree, commit), 0)

    var entry: OpaquePointer?
    defer { if let entry { git_tree_entry_free(entry) } }
    XCTAssertEqual(path.withCString { git_tree_entry_bypath(&entry, tree, $0) }, 0)

    guard let entryOID = git_tree_entry_id(entry) else {
        throw LocalGitError.repositoryCorrupted("Tree entry missing OID")
    }

    var blobOID = entryOID.pointee
    var blob: OpaquePointer?
    defer { if let blob { git_blob_free(blob) } }
    XCTAssertEqual(git_blob_lookup(&blob, repo, &blobOID), 0)

    let size = Int(git_blob_rawsize(blob))
    guard let raw = git_blob_rawcontent(blob) else { return "" }
    return String(decoding: Data(bytes: raw, count: size), as: UTF8.self)
}

private enum GitFixtureState: String, CaseIterable {
    case clean
    case dirty
    case diverged
    case conflicted

    var commitSHA: String {
        switch self {
        case .clean: "1111111111111111111111111111111111111111"
        case .dirty: "2222222222222222222222222222222222222222"
        case .diverged: "3333333333333333333333333333333333333333"
        case .conflicted: "4444444444444444444444444444444444444444"
        }
    }

    var expectedChangeCount: Int {
        switch self {
        case .clean: 0
        case .dirty: 2
        case .diverged: 3
        case .conflicted: 4
        }
    }
}

private struct GitFixtureFactory {
    static func make(state: GitFixtureState) throws -> GitFixture {
        let fm = FileManager.default
        let rootURL = fm.temporaryDirectory.appendingPathComponent("SyncMDTests-\(state.rawValue)-\(UUID().uuidString)", isDirectory: true)
        let gitURL = rootURL.appendingPathComponent(".git", isDirectory: true)
        try fm.createDirectory(at: gitURL, withIntermediateDirectories: true)

        try "ref: refs/heads/main\n".write(
            to: gitURL.appendingPathComponent("HEAD"),
            atomically: true,
            encoding: .utf8
        )
        try "state=\(state.rawValue)\n".write(
            to: gitURL.appendingPathComponent("FIXTURE_STATE"),
            atomically: true,
            encoding: .utf8
        )
        try "# Inbox\n- sync notes\n".write(
            to: rootURL.appendingPathComponent("Inbox.md"),
            atomically: true,
            encoding: .utf8
        )

        switch state {
        case .clean:
            break
        case .dirty:
            try "# Local edits\n- changed\n".write(
                to: rootURL.appendingPathComponent("LocalEdits.md"),
                atomically: true,
                encoding: .utf8
            )
            try "staged=1\nuntracked=1\n".write(
                to: gitURL.appendingPathComponent("STATUS"),
                atomically: true,
                encoding: .utf8
            )
        case .diverged:
            try "local=ahead\nremote=ahead\n".write(
                to: gitURL.appendingPathComponent("DIVERGED"),
                atomically: true,
                encoding: .utf8
            )
            try "# Diverged\nlocal branch differs\n".write(
                to: rootURL.appendingPathComponent("Diverged.md"),
                atomically: true,
                encoding: .utf8
            )
        case .conflicted:
            try "<<<<<<< ours\nlocal\n=======\nremote\n>>>>>>> theirs\n".write(
                to: rootURL.appendingPathComponent("Conflict.md"),
                atomically: true,
                encoding: .utf8
            )
            try "conflicts=1\n".write(
                to: gitURL.appendingPathComponent("MERGE_STATE"),
                atomically: true,
                encoding: .utf8
            )
        }

        let repoID = UUID()
        let repoConfig = RepoConfig(
            id: repoID,
            repoURL: "https://example.com/syncmd-fixture.git",
            branch: "main",
            authorName: "Fixture",
            authorEmail: "fixture@example.com",
            vaultFolderName: rootURL.lastPathComponent,
            customVaultBookmarkData: nil,
            customLocationIsParent: false,
            gitState: GitState(
                commitSHA: state.commitSHA,
                treeSHA: "",
                branch: "main",
                blobSHAs: [:],
                lastSyncDate: Date(timeIntervalSince1970: 0)
            )
        )

        let repoInfo = LocalRepoInfo(
            branch: "main",
            commitSHA: state.commitSHA,
            changeCount: state.expectedChangeCount
        )

        return GitFixture(
            rootURL: rootURL,
            repoConfig: repoConfig,
            repoInfo: repoInfo,
            repository: FakeGitRepository(repoInfoResult: repoInfo)
        )
    }
}

private struct GitFixture {
    let rootURL: URL
    let repoConfig: RepoConfig
    let repoInfo: LocalRepoInfo
    let repository: FakeGitRepository

    func cleanup() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func snapshot() -> [String: String] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return [:]
        }

        var result: [String: String] = [:]
        for case let fileURL as URL in enumerator {
            let isDirectory = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard !isDirectory else { continue }

            let relativePath = fileURL.path.replacingOccurrences(of: rootURL.path + "/", with: "")
            let content = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? "<binary>"
            result[relativePath] = content
        }
        return result
    }
}

private final class FakeGitRepository: GitRepositoryProtocol, @unchecked Sendable {
    var hasGitDirectoryValue: Bool = true
    var repoInfoResult: LocalRepoInfo
    var repoInfoResults: [Result<LocalRepoInfo, Error>] = []
    var repoInfoCallCount = 0
    var repoInfoGates: [AsyncGate] = []
    var pullPlanResult: PullPlan
    var pullPlanResults: [PullPlan] = []
    var pullResult: Result<LocalPullResult, Error>
    var rebaseResult: Result<LocalPullResult, Error>?
    var continueRebaseResult: Result<LocalPullResult, Error>?
    var didAbortRebase = false
    var hydrateLFSObjectsResults: [Result<GitLFSHydrateResult, Error>] = []
    var hydrateLFSCallCount = 0
    var diffResult: UnifiedDiffResult = .empty
    var commitHistoryResult: [GitCommitSummary] = []
    var commitDetailResultByOID: [String: GitCommitDetail] = [:]
    var scriptedHistoryResults: [Result<[GitCommitSummary], Error>] = []
    var scriptedDetailResults: [Result<GitCommitDetail, Error>] = []
    var historyRequests: [(limit: Int, skip: Int)] = []
    var stashEntriesResult: [GitStashEntry] = []
    var savedStashes: [(message: String, includeUntracked: Bool)] = []
    var appliedStashIndices: [Int] = []
    var poppedStashIndices: [Int] = []
    var droppedStashIndices: [Int] = []
    var discardedPaths: [String] = []
    var didDiscardAllChanges = false
    var discardChangesGate: AsyncGate?
    var discardChangesStarted: (@Sendable () -> Void)?
    var tagsResult: [GitTag] = []
    var createdTags: [(name: String, message: String?)] = []
    var deletedTagNames: [String] = []
    var pushedTagNames: [String] = []
    var branchInventoryResult: BranchInventory = .empty
    var createdBranches: [String] = []
    var switchedBranches: [String] = []
    var checkedOutRemoteBranches: [String] = []
    var deletedBranches: [String] = []
    var mergeResult: MergeResult = MergeResult(kind: .upToDate, sourceBranch: "main", newCommitSHA: "")
    var revertResult: RevertResult = RevertResult(kind: .reverted, targetOID: "", newCommitSHA: nil)
    var mergeFinalizeResult: MergeFinalizeResult = MergeFinalizeResult(newCommitSHA: "")
    var didPushCurrentBranch = false
    var didAbortMerge = false
    var conflictSessionResult: ConflictSession = .none
    var conflictSessionCallCount = 0
    var resolvedConflicts: [(path: String, strategy: ConflictResolutionStrategy)] = []
    var stagedPaths: [String] = []
    var lfsAutoTrackStageFlags: [Bool] = []
    var unstagedPaths: [String] = []
    var lfsAutoTrackingCandidatesResult: [GitLFSAutoTrackingCandidate] = []
    var lfsAutoTrackingCandidatePathRequests: [[String]?] = []
    var cloneResults: [Result<LocalCloneResult, Error>] = []
    var cloneRemoteURLs: [String] = []
    var cloneGate: AsyncGate?
    var cloneStarted = false
    var setRemoteURLCalls: [(name: String, url: String)] = []
    var setRemoteURLGate: AsyncGate?
    var pullPlanError: Error?
    var pullPlanCallCount = 0
    var executePullOnlyCallCount = 0
    var executePullOnlyResult: Result<PullExecutionResult, Error>?
    var pullFastForwardCallCount = 0
    var pullRebaseCallCount = 0
    var continueRebaseCallCount = 0
    var mergeBranchCallCount = 0
    var mergeBranchError: Error?
    var fetchRemoteCallCount = 0
    var completeMergeCallCount = 0
    var commitLocalCallCount = 0
    var pushCurrentBranchResult: Result<Void, Error>?
    var pushCurrentBranchCallCount = 0
    var pushCurrentBranchSafetyExpectations: [PushSafetyExpectation?] = []
    var commitAndPushResult: Result<LocalPushResult, Error>?
    var commitAndPushPostFailureSHA: String?
    var commitAndPushMessages: [String] = []
    var commitAndPushSafetyExpectations: [PushSafetyExpectation?] = []
    var commitAndPushGate: AsyncGate?
    var commitAndPushStarted: (@Sendable () -> Void)?
    var executePullOnlyGate: AsyncGate?
    var executePullOnlyStarted: (@Sendable () -> Void)?

    init(repoInfoResult: LocalRepoInfo) {
        self.repoInfoResult = repoInfoResult
        self.pullPlanResult = PullPlan(
            action: .upToDate,
            branch: repoInfoResult.branch,
            localCommitSHA: repoInfoResult.commitSHA,
            remoteCommitSHA: repoInfoResult.commitSHA,
            hasLocalChanges: repoInfoResult.changeCount > 0,
            aheadBy: 0,
            behindBy: 0
        )
        self.pullResult = .success(LocalPullResult(updated: false, newCommitSHA: repoInfoResult.commitSHA))
    }

    var hasGitDirectory: Bool {
        hasGitDirectoryValue
    }

    // Successful mutations must agree with subsequent status observations.
    // Preserve each test's explicit count/entry/sync-state fixtures.
    private func adoptHEAD(_ sha: String, branch: String? = nil) {
        guard !sha.isEmpty else { return }
        repoInfoResult = LocalRepoInfo(
            branch: branch ?? repoInfoResult.branch, commitSHA: sha,
            changeCount: repoInfoResult.changeCount, syncState: repoInfoResult.syncState,
            statusEntries: repoInfoResult.statusEntries
        )
    }

    func clone(remoteURL: String, pat: String, branch: String?) async throws -> LocalCloneResult {
        cloneRemoteURLs.append(remoteURL)
        cloneStarted = true
        if let cloneGate { await cloneGate.wait() }
        if !cloneResults.isEmpty {
            switch cloneResults.removeFirst() {
            case .success(let result):
                adoptHEAD(result.commitSHA, branch: result.branch)
                return result
            case .failure(let error):
                throw error
            }
        }
        return LocalCloneResult(commitSHA: repoInfoResult.commitSHA, branch: repoInfoResult.branch, fileCount: 1)
    }

    func hydrateLFSObjects(pat: String) async throws -> GitLFSHydrateResult {
        hydrateLFSCallCount += 1
        if !hydrateLFSObjectsResults.isEmpty {
            switch hydrateLFSObjectsResults.removeFirst() {
            case .success(let result):
                return result
            case .failure(let error):
                throw error
            }
        }
        return .empty
    }

    func setRemoteURL(name: String, url: String) async throws {
        if let setRemoteURLGate { await setRemoteURLGate.wait() }
        setRemoteURLCalls.append((name: name, url: url))
    }

    func pullPlan(pat: String) async throws -> PullPlan {
        pullPlanCallCount += 1
        if let pullPlanError { throw pullPlanError }
        if !pullPlanResults.isEmpty { return pullPlanResults.removeFirst() }
        return pullPlanResult
    }

    func pull(pat: String) async throws -> LocalPullResult {
        let plan = try await pullPlan(pat: pat)
        switch plan.action {
        case .upToDate:
            return LocalPullResult(updated: false, newCommitSHA: plan.localCommitSHA)
        case .blockedByLocalChanges:
            throw LocalGitError.pullBlockedByLocalChanges
        case .diverged:
            throw LocalGitError.pullDiverged
        case .remoteBranchMissing:
            throw LocalGitError.pullRemoteBranchMissing(plan.branch)
        case .fastForward:
            let result = try pullResult.get()
            adoptHEAD(result.newCommitSHA, branch: plan.branch)
            return result
        }
    }

    func executePullOnly(pat: String, expectedBranch: String?) async throws -> PullExecutionResult {
        executePullOnlyCallCount += 1
        executePullOnlyStarted?()
        if let executePullOnlyGate { await executePullOnlyGate.wait() }
        if let executePullOnlyResult {
            let execution = try executePullOnlyResult.get()
            if let result = execution.pullResult { adoptHEAD(result.newCommitSHA, branch: execution.plan.branch) }
            return execution
        }
        let plan = try await pullPlan(pat: pat)
        if let expectedBranch, expectedBranch != plan.branch {
            throw LocalGitError.wrongBranch(expected: expectedBranch, actual: plan.branch)
        }
        switch plan.action {
        case .fastForward:
            pullFastForwardCallCount += 1
            let result = try pullResult.get()
            adoptHEAD(result.newCommitSHA, branch: plan.branch)
            return PullExecutionResult(plan: plan, pullResult: result)
        case .upToDate, .blockedByLocalChanges, .diverged, .remoteBranchMissing:
            return PullExecutionResult(plan: plan, pullResult: nil)
        }
    }

    func pullFastForward(branch: String, pat: String) async throws -> LocalPullResult {
        pullFastForwardCallCount += 1
        let result = try pullResult.get()
        adoptHEAD(result.newCommitSHA, branch: branch)
        return result
    }

    func pullRebase(branch: String, pat: String, authorName: String, authorEmail: String) async throws -> LocalPullResult {
        pullRebaseCallCount += 1
        switch rebaseResult ?? pullResult {
        case .success(let result):
            adoptHEAD(result.newCommitSHA, branch: branch)
            return result
        case .failure(let error):
            throw error
        }
    }

    func unifiedDiff(path: String?) async throws -> UnifiedDiffResult {
        diffResult
    }

    func listBranches() async throws -> BranchInventory {
        branchInventoryResult
    }

    func createBranch(name: String) async throws {
        createdBranches.append(name)
    }

    func switchBranch(name: String) async throws {
        switchedBranches.append(name)
        adoptHEAD(repoInfoResult.commitSHA, branch: name)
    }

    func checkoutRemoteBranch(remoteName: String) async throws -> String {
        checkedOutRemoteBranches.append(remoteName)
        let localName = String(remoteName.split(separator: "/", maxSplits: 1).last ?? Substring(remoteName))
        adoptHEAD(repoInfoResult.commitSHA, branch: localName)
        return localName
    }

    func deleteBranch(name: String) async throws {
        deletedBranches.append(name)
    }

    func mergeBranch(name: String, authorName: String, authorEmail: String) async throws -> MergeResult {
        mergeBranchCallCount += 1
        if let mergeBranchError { throw mergeBranchError }
        adoptHEAD(mergeResult.newCommitSHA)
        return mergeResult
    }

    func pushCurrentBranch(
        pat: String,
        expectedBranch: String?,
        safetyExpectation: PushSafetyExpectation?
    ) async throws {
        if let expectedBranch, repoInfoResult.branch != expectedBranch {
            throw LocalGitError.wrongBranch(expected: expectedBranch, actual: repoInfoResult.branch)
        }
        didPushCurrentBranch = true
        pushCurrentBranchCallCount += 1
        pushCurrentBranchSafetyExpectations.append(safetyExpectation)
        if let pushCurrentBranchResult {
            switch pushCurrentBranchResult {
            case .success:
                return
            case .failure(let error):
                throw error
            }
        }
    }

    func fetchRemote(pat: String) async throws { fetchRemoteCallCount += 1 }

    func revertCommit(oid: String, message: String, authorName: String, authorEmail: String) async throws -> RevertResult {
        if let sha = revertResult.newCommitSHA { adoptHEAD(sha) }
        return revertResult
    }

    func completeMerge(message: String, authorName: String, authorEmail: String) async throws -> MergeFinalizeResult {
        completeMergeCallCount += 1
        adoptHEAD(mergeFinalizeResult.newCommitSHA)
        return mergeFinalizeResult
    }

    func abortMerge() async throws {
        didAbortMerge = true
    }

    func continueRebase(pat: String, authorName: String, authorEmail: String) async throws -> LocalPullResult {
        continueRebaseCallCount += 1
        switch continueRebaseResult ?? rebaseResult ?? pullResult {
        case .success(let result):
            adoptHEAD(result.newCommitSHA)
            return result
        case .failure(let error):
            throw error
        }
    }

    func abortRebase() async throws {
        didAbortRebase = true
    }

    func conflictSession() async throws -> ConflictSession {
        conflictSessionCallCount += 1
        return conflictSessionResult
    }

    func resolveConflict(path: String, strategy: ConflictResolutionStrategy) async throws {
        resolvedConflicts.append((path: path, strategy: strategy))
    }

    func conflictDetail(path: String) async throws -> ConflictFileDetail {
        ConflictFileDetail(lookupPath: path, ancestor: nil, ours: nil, theirs: nil)
    }

    func resolveConflictWithContent(
        path: String,
        content: Data,
        additionalPathsToRemove: [String]
    ) async throws {
        resolvedConflicts.append((path: path, strategy: .manual))
    }

    func commitLocal(message: String, authorName: String, authorEmail: String) async throws -> String {
        commitLocalCallCount += 1
        return repoInfoResult.commitSHA
    }

    func lfsAutoTrackingCandidates(paths: [String]?) async throws -> [GitLFSAutoTrackingCandidate] {
        lfsAutoTrackingCandidatePathRequests.append(paths)
        return lfsAutoTrackingCandidatesResult
    }

    func stageAll() async throws {
        try await stageAll(lfsAutoTrack: false)
    }

    func stageAll(lfsAutoTrack: Bool) async throws {
        stagedPaths.append("*")
        lfsAutoTrackStageFlags.append(lfsAutoTrack)
    }

    func stage(path: String, oldPath: String?) async throws {
        try await stage(path: path, oldPath: oldPath, lfsAutoTrack: false)
    }

    func stage(path: String, oldPath: String?, lfsAutoTrack: Bool) async throws {
        stagedPaths.append(path)
        if let oldPath { stagedPaths.append(oldPath) }
        lfsAutoTrackStageFlags.append(lfsAutoTrack)
    }

    func unstage(path: String, oldPath: String?) async throws {
        unstagedPaths.append(path)
        if let oldPath { unstagedPaths.append(oldPath) }
    }

    func discardChanges(path: String) async throws {
        discardChangesStarted?()
        if let discardChangesGate { await discardChangesGate.wait() }
        discardedPaths.append(path)
    }

    func discardAllChanges() async throws {
        didDiscardAllChanges = true
    }

    func commitAndPush(
        message: String,
        authorName: String,
        authorEmail: String,
        pat: String,
        expectedBranch: String?,
        safetyExpectation: PushSafetyExpectation?
    ) async throws -> LocalPushResult {
        if let expectedBranch, repoInfoResult.branch != expectedBranch {
            throw LocalGitError.wrongBranch(expected: expectedBranch, actual: repoInfoResult.branch)
        }
        commitAndPushSafetyExpectations.append(safetyExpectation)
        commitAndPushStarted?()
        if let commitAndPushGate { await commitAndPushGate.wait() }
        try Task.checkCancellation()
        commitAndPushMessages.append(message)
        if let commitAndPushResult {
            switch commitAndPushResult {
            case .success(let result):
                adoptHEAD(result.commitSHA)
                return result
            case .failure(let error):
                if let sha = commitAndPushPostFailureSHA {
                    repoInfoResult = LocalRepoInfo(
                        branch: repoInfoResult.branch,
                        commitSHA: sha,
                        changeCount: 0,
                        statusEntries: []
                    )
                }
                throw error
            }
        }
        return LocalPushResult(commitSHA: repoInfoResult.commitSHA)
    }

    func listStashes() async throws -> [GitStashEntry] {
        stashEntriesResult
    }

    func saveStash(message: String, authorName: String, authorEmail: String, includeUntracked: Bool) async throws -> GitStashEntry {
        savedStashes.append((message: message, includeUntracked: includeUntracked))
        let entry = GitStashEntry(index: stashEntriesResult.count, oid: UUID().uuidString.replacingOccurrences(of: "-", with: ""), message: message)
        stashEntriesResult.insert(entry, at: 0)
        return entry
    }

    func applyStash(index: Int, reinstateIndex: Bool) async throws -> StashApplyResult {
        appliedStashIndices.append(index)
        return StashApplyResult(kind: .applied, index: index)
    }

    func popStash(index: Int, reinstateIndex: Bool) async throws -> StashApplyResult {
        poppedStashIndices.append(index)
        if index < stashEntriesResult.count {
            stashEntriesResult.remove(at: index)
        }
        return StashApplyResult(kind: .applied, index: index)
    }

    func dropStash(index: Int) async throws {
        droppedStashIndices.append(index)
        if index < stashEntriesResult.count {
            stashEntriesResult.remove(at: index)
        }
    }

    func listTags() async throws -> [GitTag] { tagsResult }

    func createTag(name: String, targetOID: String?, message: String?, authorName: String, authorEmail: String) async throws -> GitTag {
        createdTags.append((name: name, message: message))
        let tag = GitTag(name: "refs/tags/\(name)", oid: UUID().uuidString.replacingOccurrences(of: "-", with: ""), kind: message == nil ? .lightweight : .annotated, message: message, targetOID: "deadbeef")
        tagsResult.append(tag)
        return tag
    }

    func deleteTag(name: String) async throws {
        deletedTagNames.append(name)
        tagsResult.removeAll { $0.shortName == name }
    }

    func pushTag(name: String, pat: String) async throws {
        pushedTagNames.append(name)
    }

    func commitHistory(limit: Int, skip: Int) async throws -> [GitCommitSummary] {
        historyRequests.append((limit, skip))
        if !scriptedHistoryResults.isEmpty {
            return try scriptedHistoryResults.removeFirst().get()
        }
        guard limit > 0 else { return [] }
        guard skip < commitHistoryResult.count else { return [] }
        let upperBound = min(commitHistoryResult.count, skip + limit)
        return Array(commitHistoryResult[skip..<upperBound])
    }

    func commitDetail(oid: String) async throws -> GitCommitDetail {
        if !scriptedDetailResults.isEmpty {
            return try scriptedDetailResults.removeFirst().get()
        }
        if let detail = commitDetailResultByOID[oid] {
            return detail
        }
        throw LocalGitError.libgit2("Commit not found: \(oid)")
    }

    func repoInfo() async throws -> LocalRepoInfo {
        repoInfoCallCount += 1
        let result = repoInfoResults.isEmpty ? .success(repoInfoResult) : repoInfoResults.removeFirst()
        if !repoInfoGates.isEmpty { await repoInfoGates.removeFirst().wait() }
        return try result.get()
    }
}

private actor EventRecorder {
    private var events: [String] = []
    func append(_ event: String) { events.append(event) }
    func values() -> [String] { events }
}

private actor CommitCachePublicationGates {
    private var history: [(AsyncGate, XCTestExpectation)] = []
    private var detail: [(AsyncGate, XCTestExpectation)] = []

    func configure(history: [(AsyncGate, XCTestExpectation)], detail: [(AsyncGate, XCTestExpectation)]) {
        self.history = history
        self.detail = detail
    }

    func wait(isDetail: Bool) async {
        let item: (AsyncGate, XCTestExpectation)
        if isDetail {
            guard !detail.isEmpty else { return }
            item = detail.removeFirst()
        } else {
            guard !history.isEmpty else { return }
            item = history.removeFirst()
        }
        item.1.fulfill()
        await item.0.wait()
    }
}

private actor AsyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private final class SynchronousThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedWasMainThread: Bool?

    func recordIsMainThread() {
        lock.lock()
        storedWasMainThread = Thread.isMainThread
        lock.unlock()
    }

    var wasMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storedWasMainThread ?? true
    }
}

private final class SerializationProbeRepository: GitRepositoryProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var concurrentOperations = 0
    private(set) var maximumConcurrentOperations = 0
    private(set) var completedOperations = 0

    var hasGitDirectory: Bool { true }

    func stageAll() async throws {
        lock.lock()
        concurrentOperations += 1
        maximumConcurrentOperations = max(maximumConcurrentOperations, concurrentOperations)
        lock.unlock()
        try await Task.sleep(for: .milliseconds(50))
        lock.lock()
        concurrentOperations -= 1
        completedOperations += 1
        lock.unlock()
    }

    func clone(remoteURL: String, pat: String, branch: String?) async throws -> LocalCloneResult { fatalError() }
    func hydrateLFSObjects(pat: String) async throws -> GitLFSHydrateResult { fatalError() }
    func setRemoteURL(name: String, url: String) async throws { fatalError() }
    func pullPlan(pat: String) async throws -> PullPlan { fatalError() }
    func pull(pat: String) async throws -> LocalPullResult { fatalError() }
    func executePullOnly(pat: String, expectedBranch: String?) async throws -> PullExecutionResult { fatalError() }
    func pullFastForward(branch: String, pat: String) async throws -> LocalPullResult { fatalError() }
    func pullRebase(branch: String, pat: String, authorName: String, authorEmail: String) async throws -> LocalPullResult { fatalError() }
    func unifiedDiff(path: String?) async throws -> UnifiedDiffResult { fatalError() }
    func listBranches() async throws -> BranchInventory { fatalError() }
    func createBranch(name: String) async throws { fatalError() }
    func switchBranch(name: String) async throws { fatalError() }
    func checkoutRemoteBranch(remoteName: String) async throws -> String { fatalError() }
    func deleteBranch(name: String) async throws { fatalError() }
    func mergeBranch(name: String, authorName: String, authorEmail: String) async throws -> MergeResult { fatalError() }
    func pushCurrentBranch(pat: String, expectedBranch: String?, safetyExpectation: PushSafetyExpectation?) async throws { fatalError() }
    func revertCommit(oid: String, message: String, authorName: String, authorEmail: String) async throws -> RevertResult { fatalError() }
    func completeMerge(message: String, authorName: String, authorEmail: String) async throws -> MergeFinalizeResult { fatalError() }
    func abortMerge() async throws { fatalError() }
    func continueRebase(pat: String, authorName: String, authorEmail: String) async throws -> LocalPullResult { fatalError() }
    func abortRebase() async throws { fatalError() }
    func conflictSession() async throws -> ConflictSession { fatalError() }
    func conflictDetail(path: String) async throws -> ConflictFileDetail { fatalError() }
    func resolveConflict(path: String, strategy: ConflictResolutionStrategy) async throws { fatalError() }
    func resolveConflictWithContent(path: String, content: Data, additionalPathsToRemove: [String]) async throws { fatalError() }
    func commitLocal(message: String, authorName: String, authorEmail: String) async throws -> String { fatalError() }
    func lfsAutoTrackingCandidates(paths: [String]?) async throws -> [GitLFSAutoTrackingCandidate] { fatalError() }
    func stage(path: String, oldPath: String?) async throws { fatalError() }
    func stage(path: String, oldPath: String?, lfsAutoTrack: Bool) async throws { fatalError() }
    func stageAll(lfsAutoTrack: Bool) async throws { try await stageAll() }
    func unstage(path: String, oldPath: String?) async throws { fatalError() }
    func discardChanges(path: String) async throws { fatalError() }
    func discardAllChanges() async throws { fatalError() }
    func commitAndPush(message: String, authorName: String, authorEmail: String, pat: String, expectedBranch: String?, safetyExpectation: PushSafetyExpectation?) async throws -> LocalPushResult { fatalError() }
    func listStashes() async throws -> [GitStashEntry] { fatalError() }
    func saveStash(message: String, authorName: String, authorEmail: String, includeUntracked: Bool) async throws -> GitStashEntry { fatalError() }
    func applyStash(index: Int, reinstateIndex: Bool) async throws -> StashApplyResult { fatalError() }
    func popStash(index: Int, reinstateIndex: Bool) async throws -> StashApplyResult { fatalError() }
    func dropStash(index: Int) async throws { fatalError() }
    func listTags() async throws -> [GitTag] { fatalError() }
    func createTag(name: String, targetOID: String?, message: String?, authorName: String, authorEmail: String) async throws -> GitTag { fatalError() }
    func deleteTag(name: String) async throws { fatalError() }
    func pushTag(name: String, pat: String) async throws { fatalError() }
    func fetchRemote(pat: String) async throws { fatalError() }
    func commitHistory(limit: Int, skip: Int) async throws -> [GitCommitSummary] { fatalError() }
    func commitDetail(oid: String) async throws -> GitCommitDetail { fatalError() }
    func repoInfo() async throws -> LocalRepoInfo { fatalError() }
}


final class GitTrackingRemovalAppStateTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = git_libgit2_init()
    }

    @MainActor
    func testDetachingUnregistersOnlySelectedRootAndPreservesNestedRepository() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        state.changeCounts[fixture.rootConfig.id] = 7
        state.changeCounts[fixture.nestedConfig.id] = 3
        let staleState = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)
        let result = try await state.removeGitTracking(plan, backupDirectory: fixture.backups)

        XCTAssertEqual(state.repos.map(\.id), [fixture.nestedConfig.id])
        XCTAssertEqual(try fixture.store.loadStrict(from: fixture.settings).map(\.id), [fixture.nestedConfig.id])
        XCTAssertNil(state.changeCounts[fixture.rootConfig.id])
        XCTAssertEqual(state.changeCounts[fixture.nestedConfig.id], 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent("nested/.git").path))
        let backupURL = try XCTUnwrap(result.backupURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.appendingPathComponent("original-git-metadata").path))
        XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent("Note.md")), Data("Keep my note\n".utf8))

        // A second AppState retaining the deleted config cannot clone over notes.
        await staleState.clone(repoID: fixture.rootConfig.id)
        XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent("Note.md")), Data("Keep my note\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
    }

    @MainActor
    func testBackupFailureRestoresRegistrationAndRetainsSource() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)
        do {
            _ = try await state.removeGitTracking(plan, backupDirectory: fixture.source)
            XCTFail("A backup inside the source must fail")
        } catch GitTrackingRemovalError.backupInsideRepository {}
        XCTAssertEqual(Set(state.repos.map(\.id)), [fixture.rootConfig.id, fixture.nestedConfig.id])
        XCTAssertEqual(Set(try fixture.store.loadStrict(from: fixture.settings).map(\.id)), [fixture.rootConfig.id, fixture.nestedConfig.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertFalse(state.isRemovingGitTracking)
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.source))
    }

    @MainActor
    func testUnreadableRepositorySettingsPreventAnyMetadataMove() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)
        try Data("malformed settings".utf8).write(to: fixture.settings)
        do {
            _ = try await state.removeGitTracking(plan, backupDirectory: fixture.backups)
            XCTFail("Settings errors must fail before metadata moves")
        } catch is RepoPersistenceStore.StoreError {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.backups.path), [])
        XCTAssertEqual(state.repos.map(\.id), [fixture.rootConfig.id, fixture.nestedConfig.id])
    }

    @MainActor
    func testDemoAndActiveSyncCannotRemoveTracking() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        state.isDemoMode = true
        do { _ = try await state.inspectGitTrackingRemoval(at: fixture.source); XCTFail("Demo must not inspect mutable folders") }
        catch is GitTrackingRemovalError {}
        state.isDemoMode = false
        state.isSyncing = true
        do { _ = try await state.inspectGitTrackingRemoval(at: fixture.source); XCTFail("Sync must finish first") }
        catch is GitTrackingRemovalError {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
    }

    @MainActor
    func testWaitingRemovalProtectsOtherAppStatesCloneAndReleasesOnCancellation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        let otherState = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)
        let gate = GitTrackingRemovalTestGate()
        let lease = Task {
            try await RepositoryOperationCoordinator.shared.withRepository(at: fixture.source) {
                await gate.enterAndWait()
            }
        }
        await gate.waitUntilEntered()
        let removal = Task { try await state.removeGitTracking(plan, backupDirectory: fixture.backups) }
        while !state.isRemovingGitTracking { await Task.yield() }
        XCTAssertTrue(AppState.isGitTrackingRemovalInProgress(at: fixture.source.deletingLastPathComponent()))
        XCTAssertTrue(AppState.isGitTrackingRemovalInProgress(at: fixture.source.appendingPathComponent("nested")))
        await otherState.clone(repoID: fixture.rootConfig.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent("Note.md")), Data("Keep my note\n".utf8))
        removal.cancel()
        await gate.release()
        _ = try await lease.value
        do { _ = try await removal.value; XCTFail("Cancellation must stop a waiting removal") }
        catch is CancellationError {}
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.source))
        XCTAssertEqual(try fixture.store.loadStrict(from: fixture.settings).count, 2)
    }

    @MainActor
    func testBackupDestinationResistsCloneAndQueuedDeletionUntilCancellationFinishes() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let backupConfig = RepoConfig(repoURL: "https://github.com/example/backups.git", branch: "main",
            authorName: "Test", authorEmail: "test@example.com", vaultFolderName: "backups",
            customVaultRelativePath: "\(fixture.base.lastPathComponent)/backups", authMethod: .none)
        let backupNote = fixture.backups.appendingPathComponent("keep.txt")
        try Data("Keep the backup folder\n".utf8).write(to: backupNote)
        let copied = expectation(description: "Git metadata copied into backup destination")
        let copyGate = DispatchSemaphore(value: 0)
        let service = GitTrackingRemovalService(enforceLocalStorage: false, copyMetadata: { source, destination in
            try FileManager.default.copyItem(at: source, to: destination)
            copied.fulfill()
            guard copyGate.wait(timeout: .now() + 10) == .success else {
                throw GitTrackingRemovalError.operation("Timed out waiting for the backup test")
            }
        })
        let state = AppState(repoPersistenceStore: fixture.store, reposFileURL: fixture.settings,
            loadPersistedState: false, gitTrackingRemovalService: service)
        state.repos = [fixture.rootConfig, fixture.nestedConfig]
        let fake = FakeGitRepository(repoInfoResult: LocalRepoInfo(branch: "main", commitSHA: "existing", changeCount: 0))
        let otherState = AppState(gitRepositoryFactory: { _ in fake }, repoPersistenceStore: fixture.store,
            reposFileURL: fixture.settings, loadPersistedState: false)
        // Simulate a second instance retaining a connection that was removed
        // from the shared settings file. The destination is currently plain.
        otherState.repos = [backupConfig]
        var removalCallbackCount = 0
        otherState.assistRepositoryRemovalHandler = { _ in removalCallbackCount += 1 }
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)

        // A deletion that was queued before backup protection began must also
        // recheck after acquiring its own working-copy lease.
        let leaseGate = GitTrackingRemovalTestGate()
        let backupLease = Task {
            try await RepositoryOperationCoordinator.shared.withRepository(at: fixture.backups) {
                await leaseGate.enterAndWait()
            }
        }
        await leaseGate.waitUntilEntered()
        let queuedDeletion = Task { await otherState.removeRepo(id: backupConfig.id, deleteLocalFiles: true) }
        let deadline = Date().addingTimeInterval(2)
        while await RepositoryOperationCoordinator.shared.queuedOperationCount(at: fixture.backups) == 0,
              Date() < deadline { await Task.yield() }
        let queuedCount = await RepositoryOperationCoordinator.shared.queuedOperationCount(at: fixture.backups)
        XCTAssertGreaterThan(queuedCount, 0)
        let removal = Task { try await state.removeGitTracking(plan, backupDirectory: fixture.backups) }
        defer {
            removal.cancel()
            copyGate.signal()
            Task { await leaseGate.release() }
        }
        await fulfillment(of: [copied], timeout: 2)
        XCTAssertTrue(AppState.isGitTrackingRemovalInProgress(at: fixture.backups))
        XCTAssertTrue(AppState.isGitTrackingRemovalInProgress(at: fixture.backups.appendingPathComponent("nested")))
        await leaseGate.release()
        try await backupLease.value
        await queuedDeletion.value
        XCTAssertNotNil(otherState.repo(id: backupConfig.id))

        await otherState.clone(repoID: backupConfig.id)
        let callbacksBeforeBlockedDeletion = removalCallbackCount
        await otherState.removeRepo(id: backupConfig.id, deleteLocalFiles: true)
        XCTAssertEqual(removalCallbackCount, callbacksBeforeBlockedDeletion,
            "A newly blocked deletion must not mutate repository settings or cancellation state")
        XCTAssertTrue(fake.cloneRemoteURLs.isEmpty)
        XCTAssertNotNil(otherState.repo(id: backupConfig.id))
        XCTAssertEqual(try Data(contentsOf: backupNote), Data("Keep the backup folder\n".utf8))
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: fixture.backups,
            includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("Git Backup ") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appendingPathComponent("git-metadata/HEAD").path))
        XCTAssertFalse(try fixture.store.loadStrict(from: fixture.settings).contains { $0.id == backupConfig.id })

        removal.cancel()
        copyGate.signal()
        do { _ = try await removal.value; XCTFail("Cancellation before moving must preserve original metadata") }
        catch is CancellationError {}
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.source))
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.backups))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertEqual(Set(try fixture.store.loadStrict(from: fixture.settings).map(\.id)),
            [fixture.rootConfig.id, fixture.nestedConfig.id])
    }

    @MainActor
    func testBackupCannotOverlapFreshPersistedWorkingCopiesBeforeAnyMutation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)
        // Write after AppState creation to require its fresh strict-load check.
        // These configs need not have a readable .git; their registered folder
        // is enough to exclude a destination that GitSync may later mutate.
        let registered = fixture.backups.appendingPathComponent("registered", isDirectory: true)
        let ancestor = fixture.backups
        let descendant = registered.appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(at: descendant, withIntermediateDirectories: true)
        let otherConfig = RepoConfig(repoURL: "https://github.com/example/registered.git", branch: "main",
            authorName: "Test", authorEmail: "test@example.com", vaultFolderName: "registered",
            customVaultRelativePath: "\(fixture.base.lastPathComponent)/backups/registered", authMethod: .none)
        try fixture.store.replaceAll([fixture.rootConfig, fixture.nestedConfig, otherConfig], at: fixture.settings)
        let originalSettings = try Data(contentsOf: fixture.settings)
        var cancellationCallbackCount = 0
        state.assistRepositoryRemovalHandler = { _ in cancellationCallbackCount += 1 }
        for destination in [registered, ancestor, descendant] {
            do {
                _ = try await state.removeGitTracking(plan, backupDirectory: destination)
                XCTFail("A backup must not overlap another persisted working copy")
            } catch GitTrackingRemovalError.backupInRepository {}
            XCTAssertEqual(try Data(contentsOf: fixture.settings), originalSettings)
            XCTAssertEqual(cancellationCallbackCount, 0)
            XCTAssertFalse(state.isRemovingGitTracking)
            XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: destination))
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        }
        let entries = try FileManager.default.subpathsOfDirectory(atPath: fixture.backups.path)
        XCTAssertFalse(entries.contains { $0.contains("Git Backup ") })
    }

    @MainActor
    func testFreshPersistedParentPreventsDetachingChildBeforeAnyMutation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)
        let parentConfig = RepoConfig(repoURL: "https://github.com/example/parent.git", branch: "main",
            authorName: "Test", authorEmail: "test@example.com", vaultFolderName: fixture.base.lastPathComponent,
            customVaultRelativePath: fixture.base.lastPathComponent, authMethod: .none)
        try fixture.store.replaceAll([fixture.rootConfig, fixture.nestedConfig, parentConfig], at: fixture.settings)
        let originalSettings = try Data(contentsOf: fixture.settings)
        var cancellationCallbackCount = 0
        state.assistRepositoryRemovalHandler = { _ in cancellationCallbackCount += 1 }
        do {
            _ = try await state.removeGitTracking(plan, backupDirectory: fixture.backups)
            XCTFail("A newly registered parent must be handled before detaching its child")
        } catch GitTrackingRemovalError.sourceInsideRepository {}
        XCTAssertEqual(try Data(contentsOf: fixture.settings), originalSettings)
        XCTAssertEqual(cancellationCallbackCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.backups.path), [])
        XCTAssertFalse(state.isRemovingGitTracking)
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.source))
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.backups))
    }

    @MainActor
    func testRemovalWithoutBackupUnregistersOnlySelectedRootAndItsAutomaticSyncEnrollment() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var rootConfig = fixture.rootConfig
        var nestedConfig = fixture.nestedConfig
        rootConfig.assist.enabled = true
        nestedConfig.assist.enabled = true
        try fixture.store.replaceAll([rootConfig, nestedConfig], at: fixture.settings)
        let state = fixture.makeState()
        state.repos = [rootConfig, nestedConfig]
        state.changeCounts[rootConfig.id] = 7
        state.changeCounts[nestedConfig.id] = 3
        var removedEnrollmentIDs: [UUID] = []
        state.assistRepositoryRemovalHandler = { config in
            if config.assist.enabled { removedEnrollmentIDs.append(config.id) }
        }
        let staleState = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)

        let result = try await state.removeGitTrackingWithoutBackup(plan)

        XCTAssertNil(result.backupURL)
        XCTAssertEqual(state.repos.map(\.id), [nestedConfig.id])
        XCTAssertEqual(try fixture.store.loadStrict(from: fixture.settings).map(\.id), [nestedConfig.id])
        XCTAssertEqual(removedEnrollmentIDs, [rootConfig.id])
        XCTAssertTrue(try XCTUnwrap(state.repo(id: nestedConfig.id)).assist.enabled)
        XCTAssertNil(state.changeCounts[rootConfig.id])
        XCTAssertEqual(state.changeCounts[nestedConfig.id], 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent("nested/.git").path))
        XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent("Note.md")), Data("Keep my note\n".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.backups.path), [])
        XCTAssertFalse(state.isRemovingGitTracking)
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.source))

        await staleState.clone(repoID: rootConfig.id)
        XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent("Note.md")), Data("Keep my note\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
    }

    @MainActor
    func testRemovalWithoutBackupCannotRunInDemoModeOrDuringSync() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)
        let originalSettings = try Data(contentsOf: fixture.settings)
        state.isDemoMode = true
        do {
            _ = try await state.removeGitTrackingWithoutBackup(plan)
            XCTFail("Demo mode must reject removal without a backup")
        } catch GitTrackingRemovalError.operation {}
        state.isDemoMode = false
        state.isSyncing = true
        do {
            _ = try await state.removeGitTrackingWithoutBackup(plan)
            XCTFail("An active foreground sync must reject removal without a backup")
        } catch GitTrackingRemovalError.operation {}
        state.isSyncing = false
        state.backgroundSyncDidBegin(repoID: fixture.rootConfig.id)
        defer { state.backgroundSyncDidFinish(repoID: fixture.rootConfig.id) }
        do {
            _ = try await state.removeGitTrackingWithoutBackup(plan)
            XCTFail("An active background sync must reject removal without a backup")
        } catch GitTrackingRemovalError.operation {}
        XCTAssertEqual(try Data(contentsOf: fixture.settings), originalSettings)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertFalse(state.isRemovingGitTracking)
    }

    @MainActor
    func testRemovalWithoutBackupRechecksFreshPendingPublicationBeforeMutation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)
        let originalSettings = try Data(contentsOf: fixture.settings)
        // The record appears after AppState and its review were created. A
        // descendant workflow must protect the entire selected source too.
        let pendingFolder = fixture.source.appendingPathComponent("nested", isDirectory: true)
        let record = FolderPublicationRecord(bookmarkData: Data(), folderName: "nested",
            folderPath: AppState.canonicalFilePath(for: pendingFolder), files: [])
        let publicationStore = FolderPublicationStore(url: fixture.settings.deletingLastPathComponent()
            .appendingPathComponent("folder-publications.json"))
        try publicationStore.save(record)
        var removalCallbacks = 0
        state.assistRepositoryRemovalHandler = { _ in removalCallbacks += 1 }

        do {
            _ = try await state.removeGitTrackingWithoutBackup(plan)
            XCTFail("Unfinished publication must prevent removing its parent Git tracking")
        } catch FolderPublicationError.unavailable {}

        XCTAssertEqual(try Data(contentsOf: fixture.settings), originalSettings)
        XCTAssertEqual(removalCallbacks, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertFalse(state.isRemovingGitTracking)
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.source))
    }

    @MainActor
    func testRemovalWithoutBackupWaitsForSourceLeaseAndCancellationPreservesRegistration() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        let otherState = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)
        let gate = GitTrackingRemovalTestGate()
        let lease = Task {
            try await RepositoryOperationCoordinator.shared.withRepository(at: fixture.source) {
                await gate.enterAndWait()
            }
        }
        await gate.waitUntilEntered()
        let removal = Task { try await state.removeGitTrackingWithoutBackup(plan) }
        let deadline = Date().addingTimeInterval(2)
        while !state.isRemovingGitTracking, Date() < deadline { await Task.yield() }
        XCTAssertTrue(state.isRemovingGitTracking)
        XCTAssertTrue(AppState.isGitTrackingRemovalInProgress(at: fixture.source))
        await otherState.clone(repoID: fixture.rootConfig.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent("Note.md")), Data("Keep my note\n".utf8))

        removal.cancel()
        await gate.release()
        try await lease.value
        do {
            _ = try await removal.value
            XCTFail("Cancellation before acquiring the source lease must preserve tracking")
        } catch is CancellationError {}
        XCTAssertEqual(Set(try fixture.store.loadStrict(from: fixture.settings).map(\.id)),
            [fixture.rootConfig.id, fixture.nestedConfig.id])
        XCTAssertFalse(state.isRemovingGitTracking)
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.source))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
    }

    @MainActor
    func testRemovalWithoutBackupRestoresRegistrationWhenReviewedMetadataChanged() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.makeState()
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)
        let changedFile = fixture.source.appendingPathComponent(".git/unreviewed")
        try Data("Changed after review".utf8).write(to: changedFile)

        do {
            _ = try await state.removeGitTrackingWithoutBackup(plan)
            XCTFail("Stale review must prevent irreversible deletion")
        } catch GitTrackingRemovalError.sourceChanged {}

        XCTAssertEqual(Set(state.repos.map(\.id)), [fixture.rootConfig.id, fixture.nestedConfig.id])
        XCTAssertEqual(Set(try fixture.store.loadStrict(from: fixture.settings).map(\.id)),
            [fixture.rootConfig.id, fixture.nestedConfig.id])
        XCTAssertEqual(try Data(contentsOf: changedFile), Data("Changed after review".utf8))
        XCTAssertFalse(state.isRemovingGitTracking)
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.source))
    }

    @MainActor
    func testIncompleteMetadataDeletionKeepsDetachedRootUnregistered() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let service = GitTrackingRemovalService(enforceLocalStorage: false, deleteMetadata: { _ in
            throw GitTrackingRemovalError.operation("Injected cleanup failure")
        })
        let state = AppState(repoPersistenceStore: fixture.store, reposFileURL: fixture.settings,
            loadPersistedState: false, gitTrackingRemovalService: service)
        state.repos = [fixture.rootConfig, fixture.nestedConfig]
        state.changeCounts[fixture.rootConfig.id] = 7
        state.changeCounts[fixture.nestedConfig.id] = 3
        var removalIDs: [UUID] = []
        state.assistRepositoryRemovalHandler = { removalIDs.append($0.id) }
        let plan = try await state.inspectGitTrackingRemoval(at: fixture.source)

        do {
            _ = try await state.removeGitTrackingWithoutBackup(plan)
            XCTFail("Cleanup failure must be reported while leaving this root disconnected")
        } catch GitTrackingRemovalError.metadataDeletionIncomplete(let metadataURL) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: metadataURL.appendingPathComponent("HEAD").path))
        }

        XCTAssertEqual(state.repos.map(\.id), [fixture.nestedConfig.id])
        XCTAssertEqual(try fixture.store.loadStrict(from: fixture.settings).map(\.id), [fixture.nestedConfig.id])
        XCTAssertEqual(removalIDs, [fixture.rootConfig.id])
        XCTAssertNil(state.changeCounts[fixture.rootConfig.id])
        XCTAssertEqual(state.changeCounts[fixture.nestedConfig.id], 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent(".git").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent("nested/.git").path))
        XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent("Note.md")), Data("Keep my note\n".utf8))
        XCTAssertFalse(state.isRemovingGitTracking)
        XCTAssertFalse(AppState.isGitTrackingRemovalInProgress(at: fixture.source))
    }

    @MainActor
    private struct Fixture {
        let base: URL
        let source: URL
        let backups: URL
        let settings: URL
        let rootConfig: RepoConfig
        let nestedConfig: RepoConfig
        let store = RepoPersistenceStore()

        init() throws {
            let documents = AppState.appDocumentsDirectory
            let name = "git-tracking-state-tests-\(UUID().uuidString)"
            base = documents.appendingPathComponent(name, isDirectory: true)
            source = base.appendingPathComponent("source", isDirectory: true)
            backups = base.appendingPathComponent("backups", isDirectory: true)
            settings = base.appendingPathComponent("repos.json")
            let nested = source.appendingPathComponent("nested", isDirectory: true)
            for folder in [nested, backups] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            for root in [source, nested] {
                var repository: OpaquePointer?
                guard git_repository_init(&repository, root.path, 0) == 0 else { throw NSError(domain: "TestGit", code: 1) }
                git_repository_free(repository)
            }
            try Data("Keep my note\n".utf8).write(to: source.appendingPathComponent("Note.md"))
            rootConfig = RepoConfig(repoURL: "https://github.com/example/root.git", branch: "main", authorName: "Test", authorEmail: "test@example.com", vaultFolderName: "source", customVaultRelativePath: "\(name)/source", authMethod: .none)
            nestedConfig = RepoConfig(repoURL: "https://github.com/example/nested.git", branch: "main", authorName: "Test", authorEmail: "test@example.com", vaultFolderName: "nested", customVaultRelativePath: "\(name)/source/nested", authMethod: .none)
            try store.replaceAll([rootConfig, nestedConfig], at: settings)
        }

        func makeState() -> AppState {
            let state = AppState(repoPersistenceStore: store, reposFileURL: settings, loadPersistedState: false)
            state.repos = [rootConfig, nestedConfig]
            return state
        }

        func cleanUp() { try? FileManager.default.removeItem(at: base) }
    }
}

private actor GitTrackingRemovalTestGate {
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var blocked: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        entered = true
        for waiter in entryWaiters { waiter.resume() }
        entryWaiters.removeAll()
        await withCheckedContinuation { blocked = $0 }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }
    func release() { blocked?.resume(); blocked = nil }
}

// MARK: - Add-a-vault flow (Tide gaps)

/// Onboarding / add-a-vault gaps: device SSH keys, remote pre-flight,
/// GitHub repo metadata, discovery status and the grouped folder review.
final class AddVaultFlowTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = git_libgit2_init()
    }

    // MARK: - OpenSSH key format

    /// Vector cross-checked with `ssh-keygen -y -f` and `ssh-keygen -lf`
    /// (OpenSSH 9) for seed 0x01 × 32, check value 0x01020304.
    func testEd25519PrivateKeyMatchesOpenSSHVector() throws {
        let seed = Data(repeating: 0x01, count: 32)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let publicKey = key.publicKey.rawRepresentation
        let pem = OpenSSHKeyFormat.ed25519PrivateKeyPEM(
            seed: seed,
            publicKey: publicKey,
            comment: "test@iphone",
            checkInt: 0x01020304
        )
        XCTAssertEqual(pem, """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        QyNTUxOQAAACCKiOPddAnxlf1S2y08ul1yymcJvx2UEhvzdIgBtA9vXAAAAJABAgMEAQID
        BAAAAAtzc2gtZWQyNTUxOQAAACCKiOPddAnxlf1S2y08ul1yymcJvx2UEhvzdIgBtA9vXA
        AAAEABAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAYqI4910CfGV/VLbLTy6XXLK
        Zwm/HZQSG/N0iAG0D29cAAAAC3Rlc3RAaXBob25lAQI=
        -----END OPENSSH PRIVATE KEY-----

        """)

        let blob = OpenSSHKeyFormat.ed25519PublicKeyBlob(publicKey: publicKey)
        XCTAssertEqual(
            OpenSSHKeyFormat.authorizedKeysLine(publicKeyBlob: blob, comment: "test@iphone"),
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIqI4910CfGV/VLbLTy6XXLKZwm/HZQSG/N0iAG0D29c test@iphone"
        )
        XCTAssertEqual(
            OpenSSHKeyFormat.sha256Fingerprint(ofPublicKeyBlob: blob),
            "SHA256:fe85JkIjo8VPe+XqXJGH5Mau1EMFdK1OdKvJUFicyA8"
        )
    }

    /// The Git LFS SSH stack (Citadel) must read the generated key.
    func testGeneratedKeyParsesWithCitadel() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pair = DeviceSSHKeyService.makeKeyPair(privateKey: key, comment: "cody@iphone")
        XCTAssertTrue(pair.privateKeyPEM.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----\n"))
        XCTAssertTrue(pair.publicKeyLine.hasPrefix("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5"))
        XCTAssertTrue(pair.publicKeyLine.hasSuffix(" cody@iphone"))
        XCTAssertTrue(DeviceSSHKeyService.parsesAsOpenSSHEd25519(pair.privateKeyPEM, seed: key.rawRepresentation))
        XCTAssertFalse(DeviceSSHKeyService.parsesAsOpenSSHEd25519(pair.privateKeyPEM, seed: Data(repeating: 0, count: 32)))

        let blob = try XCTUnwrap(OpenSSHKeyFormat.publicKeyBlob(fromAuthorizedKeysLine: pair.publicKeyLine))
        XCTAssertEqual(OpenSSHKeyFormat.sha256Fingerprint(ofPublicKeyBlob: blob), pair.fingerprint)
        XCTAssertTrue(pair.shortFingerprint.hasPrefix("SHA256:"))
        XCTAssertTrue(pair.shortFingerprint.contains("…"))
    }

    func testDefaultKeyCommentIsSanitized() {
        XCTAssertEqual(DeviceSSHKeyService.defaultComment(username: "CodyBontecou"), "codybontecou@iphone")
        XCTAssertEqual(DeviceSSHKeyService.defaultComment(username: "a b/c"), "abc@iphone")
        XCTAssertEqual(DeviceSSHKeyService.defaultComment(username: ""), "gitsync@iphone")
    }

    // MARK: - Remote pre-flight

    func testRemoteConnectionCheckListsLocalBareRepository() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("preflight-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bare = root.appendingPathComponent("remote.git", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, bare.path, 1), 0)
        git_repository_free(repo)

        let check = try await LocalGitService.checkRemoteConnection(
            remoteURL: bare.absoluteString,
            pat: GitRemoteCredentials.none.transportPayload
        )
        XCTAssertEqual(check.refCount, 0, "An empty bare repository advertises no refs")

        do {
            _ = try await LocalGitService.checkRemoteConnection(
                remoteURL: root.appendingPathComponent("missing.git").absoluteString,
                pat: GitRemoteCredentials.none.transportPayload
            )
            XCTFail("Connecting to a missing repository should fail")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    // MARK: - GitHub repo metadata

    func testGitHubRepoDecodesSizeAndLanguage() throws {
        let json = """
        [{"id": 1, "name": "reading-vault", "full_name": "cody/reading-vault", "description": null,
          "private": true, "html_url": "https://github.com/cody/reading-vault", "default_branch": "main",
          "updated_at": "2026-10-30T10:00:00Z", "owner": {"login": "cody"}, "size": 4096, "language": null},
         {"id": 2, "name": "site", "full_name": "cody/site", "description": "web",
          "private": false, "html_url": "https://github.com/cody/site", "default_branch": "main",
          "updated_at": null, "owner": {"login": "cody"}, "language": "Swift"}]
        """
        let repos = try JSONDecoder().decode([GitHubRepo].self, from: Data(json.utf8))
        XCTAssertEqual(repos[0].sizeInBytes, 4096 * 1024)
        XCTAssertTrue(repos[0].hasNotesLikeName)
        XCTAssertTrue(repos[0].hasProseLanguage)
        XCTAssertNil(repos[1].size)
        XCTAssertNil(repos[1].sizeInBytes)
        XCTAssertFalse(repos[1].hasNotesLikeName)
        XCTAssertFalse(repos[1].hasProseLanguage)
    }

    // MARK: - Discovery

    @MainActor
    func testDiscoveryLocationLineShowsBranchAndHost() {
        var repo = DiscoveredRepo(
            url: URL(fileURLWithPath: "/tmp/Obsidian/journal"),
            relativePath: "journal",
            remoteURL: "https://github.com/owner/journal.git",
            isInsideAppContainer: false
        )
        repo.branch = "main"
        XCTAssertEqual(
            RepoDiscoveryView.locationLine(for: repo, sourceName: "Obsidian"),
            "Obsidian/journal · main · github.com"
        )

        let local = DiscoveredRepo(
            url: URL(fileURLWithPath: "/tmp/old-site"),
            relativePath: "old-site",
            remoteURL: nil,
            isInsideAppContainer: false
        )
        XCTAssertEqual(RepoDiscoveryView.locationLine(for: local), "old-site · no remote")
    }

    func testWorkingTreeStatusReportsBranchAndChanges() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("discover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, work.path, 0), 0)
        defer { git_repository_free(repo) }
        try "hello".write(to: work.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)

        // Commit a.md so HEAD exists.
        var index: OpaquePointer?
        XCTAssertEqual(git_repository_index(&index, repo), 0)
        XCTAssertEqual(git_index_add_bypath(index, "a.md"), 0)
        XCTAssertEqual(git_index_write(index), 0)
        var treeOID = git_oid()
        XCTAssertEqual(git_index_write_tree(&treeOID, index), 0)
        git_index_free(index)
        var tree: OpaquePointer?
        XCTAssertEqual(git_tree_lookup(&tree, repo, &treeOID), 0)
        var signature: UnsafeMutablePointer<git_signature>?
        XCTAssertEqual(git_signature_now(&signature, "Test", "test@example.com"), 0)
        var commitOID = git_oid()
        XCTAssertEqual(git_commit_create(&commitOID, repo, "HEAD", signature, signature, nil, "init", tree, 0, nil), 0)
        git_signature_free(signature)
        git_tree_free(tree)

        let found = GitRepoScanner.discoverRepositories(root: root)
        XCTAssertEqual(found.count, 1)

        let clean = await GitRepoScanner.withWorkingTreeStatus(found)
        XCTAssertEqual(clean.first?.changeCount, 0)
        XCTAssertNotNil(clean.first?.branch)

        try "changed".write(to: work.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        try "new".write(to: work.appendingPathComponent("b.md"), atomically: true, encoding: .utf8)
        let dirty = await GitRepoScanner.withWorkingTreeStatus(found)
        XCTAssertEqual(dirty.first?.changeCount, 2)
    }

    // MARK: - Folder review summary

    func testFolderReviewSummaryGroupsFiles() {
        let big: Int64 = 48 * 1024 * 1024
        let files = [
            FolderPublicationFile(path: "a.md", size: 1_000, digest: "1", isIgnored: false),
            FolderPublicationFile(path: "img/b.png", size: 2_000, digest: "2", isIgnored: false),
            FolderPublicationFile(path: "notes/c.md", size: 500, digest: "3", isIgnored: false),
            FolderPublicationFile(path: ".DS_Store", size: 10, digest: "4", isIgnored: true),
            FolderPublicationFile(path: ".trash/old.md", size: 10, digest: "5", isIgnored: true),
            FolderPublicationFile(path: ".trash/older.md", size: 10, digest: "6", isIgnored: true),
            FolderPublicationFile(path: "trip-video.mov", size: big, digest: "7", isIgnored: false),
            FolderPublicationFile(path: ".env", size: 20, digest: "8", isIgnored: false),
        ]
        let summary = FolderReviewSummary(files: files, selectedPaths: ["a.md", "img/b.png"])
        XCTAssertEqual(summary.includedCount, 2)
        XCTAssertEqual(summary.includedBytes, 3_000)
        XCTAssertTrue(summary.includedAreNotesAndImages)
        XCTAssertEqual(summary.ignoredNames, [".DS_Store", ".trash/"])
        XCTAssertEqual(summary.ignoredTitle, ".DS_Store, .trash/")
        XCTAssertEqual(summary.oversized.map(\.path), ["trip-video.mov"])
        XCTAssertEqual(summary.sensitiveExcludedCount, 1)
        XCTAssertEqual(summary.otherExcludedCount, 1, "notes/c.md was unchecked")
    }
}

// MARK: - Tide git work (commit sheet, diff, conflict, history)

final class TideGitWorkTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = git_libgit2_init()
    }

    func testCommitMessageSuggestsDailyNoteAndRefine() {
        let en = Locale(identifier: "en_US")
        let suggestion = CommitMessageSuggester.suggest(
            for: [
                .init(path: "daily/2026-11-01.md", change: .added, added: 42),
                .init(path: "ideas/voice-memo-pipeline.md", change: .modified, added: 8, removed: 3),
            ],
            now: DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 11, day: 1).date!,
            locale: en
        )
        XCTAssertEqual(suggestion.primary, "Add Nov 1 daily note, refine voice memo pipeline")
        XCTAssertEqual(suggestion.alternatives.first, "vault backup: Nov 1")
        XCTAssertEqual(suggestion.alternatives.count, 2)
    }

    func testCommitMessageVerbsForDeleteRenameAndUpdate() {
        let message = CommitMessageSuggester.message(for: [
            .init(path: "old-inbox.md", change: .deleted, removed: 17),
        ])
        XCTAssertEqual(message, "Remove old inbox")
        XCTAssertEqual(
            CommitMessageSuggester.message(for: [.init(path: "notes/README.md", change: .modified, added: 2)]),
            "Update README"
        )
    }

    func testMergeIsolatesOnlyTheSectionBothSidesEdited() {
        let base = "# Pipeline\n\n## Step 1\nRecord.\n\n## Step 3\nTranscribe by hand.\n\n## Step 4\nShare.\n"
        let ours = "# Pipeline\n\n## Step 1\nRecord on iPhone.\n\n## Step 3\nTranscribe with on-device Whisper.\n\n## Step 4\nShare.\n"
        let theirs = "# Pipeline\n\n## Step 1\nRecord.\n\n## Step 3\nTranscribe with the API.\n\n## Step 4\nShare with Sam.\n"

        let chunks = TideTextDiff.merge(base: base, ours: ours, theirs: theirs)
        let hunks = chunks.compactMap { chunk -> TideTextDiff.ConflictHunk? in
            if case .conflict(let hunk) = chunk { return hunk } else { return nil }
        }
        XCTAssertEqual(hunks.count, 1, "One-sided edits merge cleanly; only Step 3 conflicts")
        XCTAssertEqual(hunks.first?.heading, "## Step 3")
        XCTAssertEqual(hunks.first?.ours, ["Transcribe with on-device Whisper."])
        XCTAssertEqual(hunks.first?.theirs, ["Transcribe with the API."])

        let merged = TideTextDiff.assemble(chunks, choices: [0: .theirs], trailingNewline: true)
        XCTAssertEqual(merged, "# Pipeline\n\n## Step 1\nRecord on iPhone.\n\n## Step 3\nTranscribe with the API.\n\n## Step 4\nShare with Sam.\n")
    }

    func testWordRunsMarkOnlyChangedWords() {
        let runs = TideTextDiff.wordRuns(old: "Transcribe with the API, then summarize", new: "Transcribe with on-device Whisper, then tag")
        let changedNew = runs.new.filter(\.1).map(\.0).joined()
        XCTAssertTrue(changedNew.contains("Whisper"))
        XCTAssertFalse(changedNew.contains("Transcribe"))
        XCTAssertEqual(runs.new.map(\.0).joined(), "Transcribe with on-device Whisper, then tag")
    }

    func testLineStatsAndChangedLineCount() {
        let patch = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,3 +1,4 @@\n a\n-b\n+B\n+c\n d\n"
        XCTAssertEqual(GitLineStats(patch: patch), GitLineStats(added: 2, removed: 1))
        XCTAssertEqual(GitLineStats.changedLineCount(patch: patch), 2)
    }

    func testFileHistoryListsOnlyCommitsTouchingPath() async throws {
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-FileHistory")
        defer { try? FileManager.default.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        let note = repoURL.appendingPathComponent("note.md")
        let other = repoURL.appendingPathComponent("other.md")

        try "one\n".write(to: note, atomically: true, encoding: .utf8)
        try await service.stage(path: "note.md")
        _ = try await service.commitLocal(message: "Add note", authorName: "Tests", authorEmail: "tests@example.com")
        try "x\n".write(to: other, atomically: true, encoding: .utf8)
        try await service.stage(path: "other.md")
        _ = try await service.commitLocal(message: "Add other", authorName: "Tests", authorEmail: "tests@example.com")
        try "two\n".write(to: note, atomically: true, encoding: .utf8)
        try await service.stage(path: "note.md")
        _ = try await service.commitLocal(message: "Edit note", authorName: "Tests", authorEmail: "tests@example.com")

        let history = try await service.fileHistory(path: "note.md")
        XCTAssertEqual(history.map(\.message), ["Edit note", "Add note"])
        let head = try await service.commitSummary(revision: "HEAD")
        XCTAssertEqual(head?.message, "Edit note")
        let missing = try await service.commitSummary(revision: "MERGE_HEAD")
        XCTAssertNil(missing)
    }

    func testFileHistoryWalksMergedBranchCommitsAndSkipsUnrelatedMerges() async throws {
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-MergeHistory")
        defer { try? FileManager.default.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        func commit(_ content: String, to path: String, message: String) async throws {
            try content.write(to: repoURL.appendingPathComponent(path), atomically: true, encoding: .utf8)
            try await service.stage(path: path)
            _ = try await service.commitLocal(message: message, authorName: "Tests", authorEmail: "tests@example.com")
        }

        try await commit("one\n", to: "note.md", message: "Add note")
        try await commit("x\n", to: "other.md", message: "Add other")
        let mainBranch = try await service.repoInfo().branch
        try await service.createBranch(name: "feature")
        try await service.switchBranch(name: "feature")
        try await commit("two\n", to: "note.md", message: "Edit note on feature")
        try await service.switchBranch(name: mainBranch)
        try await commit("y\n", to: "other.md", message: "Edit other on main")

        // Merge commit with parents [main, feature]: note.md matches the feature parent.
        try "two\n".write(to: repoURL.appendingPathComponent("note.md"), atomically: true, encoding: .utf8)
        try await service.stage(path: "note.md")
        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            XCTAssertEqual(git_repository_open(&repo, repoURL.path), 0)
            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            XCTAssertEqual(git_repository_index(&index, repo), 0)
            var treeOID = git_oid()
            XCTAssertEqual(git_index_write_tree(&treeOID, index), 0)
            var tree: OpaquePointer?
            defer { if let tree { git_tree_free(tree) } }
            XCTAssertEqual(git_tree_lookup(&tree, repo, &treeOID), 0)
            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }
            XCTAssertEqual(git_repository_head(&headRef, repo), 0)
            var mainOID = git_reference_target(headRef).pointee
            var featureRef: OpaquePointer?
            defer { if let featureRef { git_reference_free(featureRef) } }
            XCTAssertEqual(git_reference_lookup(&featureRef, repo, "refs/heads/feature"), 0)
            var featureOID = git_reference_target(featureRef).pointee
            var mainCommit: OpaquePointer?
            var featureCommit: OpaquePointer?
            defer {
                if let mainCommit { git_commit_free(mainCommit) }
                if let featureCommit { git_commit_free(featureCommit) }
            }
            XCTAssertEqual(git_commit_lookup(&mainCommit, repo, &mainOID), 0)
            XCTAssertEqual(git_commit_lookup(&featureCommit, repo, &featureOID), 0)
            var sig: UnsafeMutablePointer<git_signature>?
            defer { if let sig { git_signature_free(sig) } }
            XCTAssertEqual(git_signature_now(&sig, "Tests", "tests@example.com"), 0)
            var parents: [OpaquePointer?] = [mainCommit, featureCommit]
            var mergeOID = git_oid()
            XCTAssertEqual(
                git_commit_create(&mergeOID, repo, "HEAD", sig, sig, nil, "Merge feature", tree, 2, &parents),
                0
            )
        }.value

        let history = try await service.fileHistory(path: "note.md")
        XCTAssertEqual(history.map(\.message), ["Edit note on feature", "Add note"])
        let other = try await service.fileHistory(path: "other.md")
        XCTAssertEqual(other.map(\.message), ["Edit other on main", "Add other"])
    }

    func testFileHistoryOfFolderListsOnlyCommitsInsideIt() async throws {
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-FolderHistory")
        defer { try? FileManager.default.removeItem(at: repoURL) }
        let service = LocalGitService(localURL: repoURL)
        func commit(_ content: String?, to path: String, message: String) async throws {
            let url = repoURL.appendingPathComponent(path)
            if let content {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
            } else {
                try FileManager.default.removeItem(at: url)
            }
            try await service.stageAll()
            _ = try await service.commitLocal(message: message, authorName: "Tests", authorEmail: "tests@example.com")
        }

        try await commit("root\n", to: "readme.md", message: "Add readme")
        try await commit("one\n", to: "notes/ideas/one.md", message: "Add one")
        try await commit("sibling\n", to: "notes/log.md", message: "Add sibling")
        try await commit("prefix\n", to: "notes/ideas-old/x.md", message: "Add similar name")
        try await commit("deep\n", to: "notes/ideas/deep/two.md", message: "Add deep")
        try await commit("one, edited\n", to: "notes/ideas/one.md", message: "Edit one")
        try await commit("root, edited\n", to: "readme.md", message: "Edit readme")
        try await commit(nil, to: "notes/ideas/one.md", message: "Delete one")

        // The path exactly as the file browser hands it to the history sheet.
        let items = try FileBrowserView.listContents(
            of: repoURL.appendingPathComponent("notes", isDirectory: true), parentRelativePath: "notes")
        let folder = try XCTUnwrap(items.first { $0.name == "ideas" })
        XCTAssertTrue(folder.isDirectory)
        XCTAssertEqual(folder.relativePath, "notes/ideas")

        let nested = try await service.fileHistory(path: folder.relativePath)
        XCTAssertEqual(nested.map(\.message), ["Delete one", "Edit one", "Add deep", "Add one"])
        let parent = try await service.fileHistory(path: "notes")
        XCTAssertEqual(parent.map(\.message),
                       ["Delete one", "Edit one", "Add deep", "Add similar name", "Add sibling", "Add one"])

        // Deleting the last file removes the folder's entry; that commit still counts.
        try await commit(nil, to: "notes/ideas/deep/two.md", message: "Delete deep")
        let removed = try await service.fileHistory(path: folder.relativePath)
        XCTAssertEqual(removed.map(\.message), ["Delete deep", "Delete one", "Edit one", "Add deep", "Add one"])
        let unknown = try await service.fileHistory(path: "notes/new")
        XCTAssertTrue(unknown.isEmpty)
    }
}

// MARK: - Vault watch (Split View "watching" panel)

final class VaultWatchTests: XCTestCase {
    func testFutureFileDateBecomesIdleAndEligibleAfterObservedPause() {
        let start = Date(timeIntervalSince1970: 1_000)
        let future = start.addingTimeInterval(1_000_000)
        var activity = VaultWatchFileActivity()
        activity.update(["future.md": future], observedAt: start)
        XCTAssertEqual(activity.dates["future.md"], start)
        activity.update(["future.md": future], observedAt: start.addingTimeInterval(121))
        XCTAssertEqual(activity.dates["future.md"], start)
        XCTAssertTrue(VaultWatchSettings.shouldAutoCommit(
            changeCount: 1, lastActivity: activity.dates.values.max(),
            lastAutoCommittedActivity: nil, now: start.addingTimeInterval(121)))
        activity.update(["future.md": future.addingTimeInterval(1)], observedAt: start.addingTimeInterval(122))
        XCTAssertFalse(VaultWatchSettings.shouldAutoCommit(
            changeCount: 1, lastActivity: activity.dates.values.max(),
            lastAutoCommittedActivity: nil, now: start.addingTimeInterval(123)))
        activity.update([:], observedAt: start.addingTimeInterval(124))
        XCTAssertTrue(activity.dates.isEmpty)
    }

    func testHistoricalFileDatesKeepTheirExistingAge() {
        let now = Date(timeIntervalSince1970: 1_000)
        var activity = VaultWatchFileActivity()
        activity.update(["old.md": now.addingTimeInterval(-300)], observedAt: now)
        XCTAssertEqual(activity.dates["old.md"], now.addingTimeInterval(-300))
    }

    func testAutoCommitWaitsForTwoMinutePause() {
        let edit = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(VaultWatchSettings.shouldAutoCommit(
            changeCount: 3, lastActivity: edit, lastAutoCommittedActivity: nil,
            now: edit.addingTimeInterval(119)))
        XCTAssertTrue(VaultWatchSettings.shouldAutoCommit(
            changeCount: 3, lastActivity: edit, lastAutoCommittedActivity: nil,
            now: edit.addingTimeInterval(120)))
    }

    func testAutoCommitNeedsChangesAndFiresOncePerPause() {
        let edit = Date(timeIntervalSince1970: 1_000)
        let later = edit.addingTimeInterval(600)
        XCTAssertFalse(VaultWatchSettings.shouldAutoCommit(
            changeCount: 0, lastActivity: edit, lastAutoCommittedActivity: nil, now: later))
        XCTAssertFalse(VaultWatchSettings.shouldAutoCommit(
            changeCount: 2, lastActivity: nil, lastAutoCommittedActivity: nil, now: later))
        XCTAssertFalse(VaultWatchSettings.shouldAutoCommit(
            changeCount: 2, lastActivity: edit, lastAutoCommittedActivity: edit, now: later))
        XCTAssertTrue(VaultWatchSettings.shouldAutoCommit(
            changeCount: 2, lastActivity: edit.addingTimeInterval(10),
            lastAutoCommittedActivity: edit, now: later))
    }

    func testAutoCommitSettingIsPerVault() {
        let defaults = UserDefaults(suiteName: "VaultWatchTests-\(UUID().uuidString)")!
        let a = UUID(), b = UUID()
        VaultWatchSettings.setAutoCommitEnabled(true, repoID: a, defaults: defaults)
        XCTAssertTrue(VaultWatchSettings.autoCommitEnabled(repoID: a, defaults: defaults))
        XCTAssertFalse(VaultWatchSettings.autoCommitEnabled(repoID: b, defaults: defaults))
    }

    func testWatchedFoldersSkipHiddenFolders() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-watch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in ["daily", "ideas/drafts", ".git/objects", ".obsidian"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let rootPath = root.resolvingSymlinksInPath().path
        let names = Set(VaultFolderWatcher.folders(under: root).map {
            $0.resolvingSymlinksInPath().path.replacingOccurrences(of: rootPath, with: "")
        })
        XCTAssertEqual(names, ["", "/daily", "/ideas", "/ideas/drafts"])
    }
}

// MARK: - App unlock

final class AppUnlockTests: XCTestCase {
    func testBuildsBeforeTheFreeCutoffCountAsPaidAppPurchases() {
        XCTAssertTrue(AppUnlock.isPaidAppVersion("1"))
        XCTAssertTrue(AppUnlock.isPaidAppVersion("202608291050"))
        XCTAssertTrue(AppUnlock.isPaidAppVersion(String(AppUnlock.firstFreeBuild - 1)))
    }

    func testFreeBuildsAndSandboxReceiptsDoNotUnlock() {
        XCTAssertFalse(AppUnlock.isPaidAppVersion(String(AppUnlock.firstFreeBuild)))
        XCTAssertFalse(AppUnlock.isPaidAppVersion(String(AppUnlock.firstFreeBuild + 1)))
        // The sandbox and Xcode StoreKit testing report "1.0".
        XCTAssertFalse(AppUnlock.isPaidAppVersion("1.0"))
        XCTAssertFalse(AppUnlock.isPaidAppVersion(""))
    }

    @MainActor
    func testCachedUnlockSurvivesRelaunch() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "AppUnlockTests"))
        defaults.removePersistentDomain(forName: "AppUnlockTests")
        defer { defaults.removePersistentDomain(forName: "AppUnlockTests") }

        XCTAssertFalse(AppUnlock(defaults: defaults).isUnlocked)

        defaults.set(AppUnlock.Reason.paidAppPurchase.rawValue, forKey: "appUnlock.reason")
        XCTAssertTrue(AppUnlock(defaults: defaults).isUnlocked)
    }
    /// A free build numbered below the cutoff would read as a paid-app
    /// purchase in every new download's receipt and unlock everyone.
    func testShippingBuildIsAtOrAboveTheFreeCutoff() throws {
        guard FeatureFlags.hardPaywallEnabled else { return }
        let raw = try XCTUnwrap(Bundle(for: AppUnlock.self).object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        let build = try XCTUnwrap(Int64(raw))
        XCTAssertGreaterThanOrEqual(build, AppUnlock.firstFreeBuild)
        XCTAssertFalse(AppUnlock.isPaidAppVersion(raw))
    }
}

// MARK: - Vault check

@MainActor
final class VaultPreflightTests: XCTestCase {
    private func makePreflight(branch: String? = nil) -> VaultPreflight {
        VaultPreflight(target: .init(
            name: "notes",
            repoURL: "https://github.com/cody/notes",
            branch: branch,
            transportPayload: "",
            gitHubToken: "token"
        ))
    }

    private func check(_ preflight: VaultPreflight, _ kind: VaultPreflight.Kind) -> VaultPreflight.Check? {
        preflight.checks.first { $0.kind == kind }
    }

    func testWritableVaultIsReadyWithEveryFact() {
        let preflight = makePreflight()
        var facts = GitHubRepoPreflight(canPush: true, defaultBranch: "main", sizeInBytes: 2_048_000)
        facts.fileCount = 1204
        facts.fileCountIsPartial = true
        facts.lfsFileCount = 3
        facts.hasObsidianFolder = true
        facts.hasObsidianGitPlugin = true
        preflight.apply(facts)

        XCTAssertEqual(preflight.phase, .ready)
        XCTAssertEqual(check(preflight, .access)?.status, .passed)
        XCTAssertEqual(check(preflight, .branch)?.detail, "main")
        XCTAssertEqual(check(preflight, .size)?.status, .passed)
        XCTAssertTrue(check(preflight, .size)?.detail?.hasSuffix("1,204+") == true)
        XCTAssertEqual(check(preflight, .lfs)?.detail, "3 files")
        XCTAssertEqual(check(preflight, .obsidian)?.status, .passed)
        XCTAssertTrue(preflight.hasObsidianGitPlugin)
        XCTAssertEqual(preflight.remoteLine, "cody/notes · main")
    }

    func testReadOnlyBlocksUntilAccepted() {
        let preflight = makePreflight()
        var facts = GitHubRepoPreflight(canPush: false, defaultBranch: "main")
        facts.fileCount = 1
        preflight.apply(facts)

        XCTAssertEqual(preflight.phase, .blocked(.readOnly))
        XCTAssertEqual(check(preflight, .access)?.status, .failed)
        XCTAssertEqual(check(preflight, .obsidian)?.status, .warning)

        preflight.continueReadOnly()
        XCTAssertEqual(preflight.phase, .ready)
        XCTAssertTrue(preflight.acceptedReadOnly)
    }

    func testUnknownPermissionAndEmptyRepoStillReady() {
        let preflight = makePreflight(branch: "drafts")
        var facts = GitHubRepoPreflight(canPush: nil, defaultBranch: "main")
        facts.isEmpty = true
        facts.fileCount = 0
        preflight.apply(facts)

        XCTAssertEqual(preflight.phase, .ready)
        XCTAssertEqual(check(preflight, .branch)?.detail, "drafts")
        XCTAssertEqual(check(preflight, .obsidian)?.detail, "empty repo")
        XCTAssertEqual(preflight.gitHubWebURL?.absoluteString, "https://github.com/cody/notes")
    }
}

// MARK: - QA fixes 2026-11-07: names, paths, push bytes

@MainActor
final class NameValidationTests: XCTestCase {
    func testVaultFolderNameRejectsTraversalSeparatorsAndReservedNames() {
        XCTAssertEqual(VaultFolderName.issue(for: ""), .empty)
        XCTAssertEqual(VaultFolderName.issue(for: "   "), .empty)
        XCTAssertEqual(VaultFolderName.issue(for: "."), .reserved)
        XCTAssertEqual(VaultFolderName.issue(for: ".."), .reserved)
        XCTAssertEqual(VaultFolderName.issue(for: "../Library/qa-traversal"), .separator)
        XCTAssertEqual(VaultFolderName.issue(for: "a/b"), .separator)
        XCTAssertEqual(VaultFolderName.issue(for: "a:b"), .separator)
        XCTAssertEqual(VaultFolderName.issue(for: ".hidden"), .leadingDot)
        XCTAssertEqual(VaultFolderName.issue(for: "tab\there"), .controlCharacter)
        XCTAssertEqual(VaultFolderName.issue(for: String(repeating: "a", count: 256)), .tooLong)
        XCTAssertNil(VaultFolderName.issue(for: String(repeating: "a", count: 255)))
        XCTAssertNil(VaultFolderName.issue(for: "git-tools-fixture"))
        XCTAssertNil(VaultFolderName.issue(for: "My Notes 2026.11"))
    }

    func testVaultFolderNameUniqueAppendsNumericSuffix() {
        let taken: Set<String> = ["notes", "notes-2"]
        XCTAssertEqual(VaultFolderName.unique("notes") { taken.contains($0) }, "notes-3")
        XCTAssertEqual(VaultFolderName.unique("fresh") { taken.contains($0) }, "fresh")
    }

    func testVaultFolderContainmentRejectsEscapesAndParentItself() {
        let parent = URL(fileURLWithPath: "/tmp/container/Documents", isDirectory: true)
        XCTAssertTrue(VaultFolderName.isContained(parent.appendingPathComponent("notes"), in: parent))
        XCTAssertFalse(VaultFolderName.isContained(parent.appendingPathComponent("../Library/x"), in: parent))
        XCTAssertFalse(VaultFolderName.isContained(parent.appendingPathComponent(".."), in: parent))
        XCTAssertFalse(VaultFolderName.isContained(parent, in: parent))
        XCTAssertFalse(VaultFolderName.isContained(URL(fileURLWithPath: "/tmp/container/DocumentsX/a"), in: parent))
    }

    /// Bookmarks into another app's container (e.g. Obsidian) resolve as
    /// /private/var/..., which Foundation shortens to /var/... only for paths
    /// that exist. A not-yet-cloned vault folder must still count as inside.
    func testAuthorFieldFollowsIdentityChangesButKeepsTypedValues() {
        // Empty field takes the new identity.
        XCTAssertEqual(AuthorFieldDefault.updated("", previousDefault: "", newDefault: "Cody"), "Cody")
        // A value prefilled from the previous identity follows the new one.
        XCTAssertEqual(AuthorFieldDefault.updated("Demo User", previousDefault: "Demo User", newDefault: "Cody"), "Cody")
        XCTAssertEqual(AuthorFieldDefault.updated("old@example.com ", previousDefault: "old@example.com", newDefault: "new@example.com"), "new@example.com")
        // A value the user typed is kept.
        XCTAssertEqual(AuthorFieldDefault.updated("My Name", previousDefault: "", newDefault: "Cody"), "My Name")
    }

    func testGitHubNoreplyEmailUsesIdWhenKnown() throws {
        XCTAssertEqual(GitHubService.noreplyEmail(id: 583231, login: "octocat"), "583231+octocat@users.noreply.github.com")
        XCTAssertEqual(GitHubService.noreplyEmail(id: nil, login: "octocat"), "octocat@users.noreply.github.com")
        let user = try JSONDecoder().decode(GitHubUser.self, from: Data(#"{"id":583231,"login":"octocat","name":null,"email":null,"avatar_url":null}"#.utf8))
        XCTAssertEqual(user.id, 583231)
    }

    func testVaultFolderContainmentAcceptsMissingChildUnderPrivateSymlinkedParent() throws {
        let name = "containment-\(UUID().uuidString)"
        let parent = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let child = parent.appendingPathComponent("myself.md-vault", isDirectory: true)
        XCTAssertTrue(VaultFolderName.isContained(child, in: parent))
        XCTAssertTrue(VaultFolderName.isContained(child.appendingPathComponent("nested/deeper"), in: parent))
        XCTAssertFalse(VaultFolderName.isContained(parent, in: parent))
        XCTAssertEqual(AppState.canonicalFilePath(for: child),
                       AppState.canonicalFilePath(for: URL(fileURLWithPath: "/tmp/\(name)/myself.md-vault")))
    }

    /// Issue #85: a fresh clone into a picked location (e.g. On My iPhone ›
    /// Obsidian or iCloud Drive › Obsidian) must pass the containment check
    /// whichever way the `/private` prefix, trailing slashes and missing
    /// folders fall on either side.
    func testVaultFolderContainmentNormalizesPrivatePrefixesAndTrailingSlashes() throws {
        let name = "containment-\(UUID().uuidString)"
        let shortParent = "/tmp/\(name)"
        let longParent = "/private/tmp/\(name)"
        try FileManager.default.createDirectory(atPath: longParent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: longParent) }

        for parentPath in [shortParent, longParent, shortParent + "/", longParent + "/", longParent + "//"] {
            let parent = URL(fileURLWithPath: parentPath, isDirectory: true)
            for childBase in [shortParent, longParent] {
                for suffix in ["/Vault", "/Vault/", "/Vault/nested/deeper", "/./Vault"] {
                    let child = URL(fileURLWithPath: childBase + suffix)
                    XCTAssertTrue(VaultFolderName.isContained(child, in: parent), "\(child.path) in \(parentPath)")
                }
                XCTAssertFalse(VaultFolderName.isContained(URL(fileURLWithPath: childBase), in: parent), parentPath)
                XCTAssertFalse(VaultFolderName.isContained(URL(fileURLWithPath: childBase + "/"), in: parent), parentPath)
                XCTAssertFalse(VaultFolderName.isContained(URL(fileURLWithPath: childBase + "X/Vault"), in: parent), parentPath)
                XCTAssertFalse(VaultFolderName.isContained(URL(fileURLWithPath: childBase + "/../Vault"), in: parent), parentPath)
                XCTAssertFalse(VaultFolderName.isContained(URL(fileURLWithPath: childBase + "/Vault/../.."), in: parent), parentPath)
            }
        }

        // An existing vault folder (cloning again after the files were
        // deleted) must still count as inside, under either spelling.
        try FileManager.default.createDirectory(atPath: longParent + "/Vault", withIntermediateDirectories: true)
        XCTAssertTrue(VaultFolderName.isContained(URL(fileURLWithPath: longParent + "/Vault"),
                                                  in: URL(fileURLWithPath: shortParent + "/")))
        XCTAssertTrue(VaultFolderName.isContained(URL(fileURLWithPath: shortParent + "/Vault/"),
                                                  in: URL(fileURLWithPath: longParent)))
        XCTAssertEqual(AppState.canonicalFilePath(for: URL(fileURLWithPath: longParent + "/Vault/")),
                       AppState.canonicalFilePath(for: URL(fileURLWithPath: shortParent + "/Vault")))
    }

    /// Neither the picked location nor the vault folder has to exist for the
    /// check (another app's container can be unreadable until its scope is
    /// started); `/private/var` and `/var` still compare equal.
    func testVaultFolderContainmentAcceptsMissingParentUnderEitherVarSpelling() {
        let container = "var/mobile/Containers/Data/Application/\(UUID().uuidString)/Documents"
        for parentPath in ["/\(container)", "/private/\(container)", "/\(container)/"] {
            let parent = URL(fileURLWithPath: parentPath, isDirectory: true)
            XCTAssertTrue(VaultFolderName.isContained(URL(fileURLWithPath: "/private/\(container)/Vault"), in: parent))
            XCTAssertTrue(VaultFolderName.isContained(URL(fileURLWithPath: "/\(container)/Vault/"), in: parent))
            XCTAssertFalse(VaultFolderName.isContained(URL(fileURLWithPath: "/private/\(container)"), in: parent))
            XCTAssertFalse(VaultFolderName.isContained(URL(fileURLWithPath: "/\(container)Other/Vault"), in: parent))
        }
        XCTAssertEqual(AppState.canonicalFilePath(for: URL(fileURLWithPath: "/private/\(container)/Vault")),
                       "/\(container)/Vault")
    }

    func testPrivatePrefixIsOnlyStrippedFromSystemFirmlinks() {
        XCTAssertEqual(VaultFolderName.withoutPrivatePrefix("/private/var/mobile"), "/var/mobile")
        XCTAssertEqual(VaultFolderName.withoutPrivatePrefix("/private/var"), "/var")
        XCTAssertEqual(VaultFolderName.withoutPrivatePrefix("/private/tmp/a"), "/tmp/a")
        XCTAssertEqual(VaultFolderName.withoutPrivatePrefix("/private/etc/hosts"), "/etc/hosts")
        XCTAssertEqual(VaultFolderName.withoutPrivatePrefix("/private/variable/a"), "/private/variable/a")
        XCTAssertEqual(VaultFolderName.withoutPrivatePrefix("/private"), "/private")
        XCTAssertEqual(VaultFolderName.withoutPrivatePrefix("/Users/private/var"), "/Users/private/var")
    }

    /// Fresh setup (issue #85): a new vault cloned into a picked parent whose
    /// bookmark resolves with the other `/private` spelling and a trailing
    /// slash is not reported as outside its location.
    @MainActor
    func testFreshCloneIntoPickedLocationIsNotOutsideItsLocation() throws {
        let state = AppState(loadPersistedState: false)
        let name = "fresh-\(UUID().uuidString.prefix(8))"
        let pickedPath = "/private/tmp/\(name)/Obsidian"
        try FileManager.default.createDirectory(atPath: pickedPath, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: "/private/tmp/\(name)") }
        let vault = RepoConfig(repoURL: "https://github.com/Owner/Notes.git", branch: "main", authorName: "A",
                               authorEmail: "a@example.com", vaultFolderName: "Notes", customLocationIsParent: true)
        state.repos = [vault]
        let anchor = URL(fileURLWithPath: "/tmp/\(name)/Obsidian/", isDirectory: true)
        let target = URL(fileURLWithPath: pickedPath, isDirectory: true).appendingPathComponent("Notes", isDirectory: true)
        XCTAssertNil(state.cloneTargetConflict(target, repoID: vault.id, anchor: anchor))
        XCTAssertEqual(state.cloneTargetAssessment(target, repoID: vault.id, anchor: anchor), .replaceable)

        // Cloning again after the vault's files were deleted in Files or
        // Obsidian leaves an empty folder behind; it is still replaceable.
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        XCTAssertEqual(state.cloneTargetAssessment(target, repoID: vault.id, anchor: anchor), .replaceable)

        let elsewhere = URL(fileURLWithPath: "/private/tmp/\(name)/Other/Notes", isDirectory: true)
        XCTAssertEqual(state.cloneTargetConflict(elsewhere, repoID: vault.id, anchor: anchor),
                       AppState.cloneTargetOutsideLocationMessage(folderName: "Notes", usesChosenLocation: false))
    }

    /// The recovery messages ship translated in every language the app ships,
    /// under the keys `String(localized:)` looks up.
    func testOutsideLocationMessagesAreTranslatedInEveryShippedLanguage() throws {
        let keys = [
            "GitSync.md couldn't confirm that the folder “%@” is inside the location you chose. Remove this vault, add it again and choose the location again under Clone To.",
            "The folder “%@” is outside this vault's location. Remove this vault and add it again with a different folder name.",
        ]
        let appBundle = Bundle(for: AppState.self)
        // The languages the app ships are the project's knownRegions. The catalog can also hold languages isobot's
        // i18n train is still filling in, a few thousand strings a night, which can't have every string yet.
        let project = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sync.md.xcodeproj/project.pbxproj")
        let regions = try XCTUnwrap(String(contentsOf: project, encoding: .utf8)
            .components(separatedBy: "knownRegions = (").dropFirst().first?
            .components(separatedBy: ");").first)
        let languages = regions.components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\""))) }
            .filter { !$0.isEmpty && $0 != "en" && $0 != "Base" }
        XCTAssertGreaterThanOrEqual(languages.count, 25, "\(languages)")
        for language in languages {
            let path = try XCTUnwrap(appBundle.path(forResource: language, ofType: "lproj"), language)
            let bundle = try XCTUnwrap(Bundle(path: path), language)
            for key in keys {
                let value = bundle.localizedString(forKey: key, value: "<missing>", table: nil)
                XCTAssertNotEqual(value, "<missing>", "\(language): \(key)")
                XCTAssertNotEqual(value, key, "\(language) falls back to English")
                XCTAssertEqual(value.components(separatedBy: "%@").count, 2, "\(language) keeps the folder placeholder")
            }
        }
    }

    func testOutsideLocationMessageSaysHowToRecover() {
        let chosen = AppState.cloneTargetOutsideLocationMessage(folderName: "Notes", usesChosenLocation: true)
        XCTAssertTrue(chosen.contains("Notes"))
        XCTAssertTrue(chosen.contains("choose the location again"))
        let fallback = AppState.cloneTargetOutsideLocationMessage(folderName: "Notes", usesChosenLocation: false)
        XCTAssertTrue(fallback.contains("add it again"))
        XCTAssertFalse(fallback.contains("Choose a different folder name"))
    }

    func testGitHubShorthandRejectsDotSegments() {
        XCTAssertNil(GitRemoteURL.parse("../.."))
        XCTAssertNil(GitRemoteURL.parse("owner/.."))
        XCTAssertNil(GitRemoteURL.parse("./repo"))
        XCTAssertEqual(GitRemoteURL.parse("owner/repo")?.repoName, "repo")
    }

    func testNoteFileNameAppendsMarkdownUnlessTextExtension() {
        XCTAssertEqual(NoteFileName.finalName(for: "standup 2026.11.07"), "standup 2026.11.07.md")
        XCTAssertEqual(NoteFileName.finalName(for: "v1.2"), "v1.2.md")
        XCTAssertEqual(NoteFileName.finalName(for: "ideas"), "ideas.md")
        XCTAssertEqual(NoteFileName.finalName(for: "ideas.md"), "ideas.md")
        XCTAssertEqual(NoteFileName.finalName(for: "README.MARKDOWN"), "README.MARKDOWN")
        XCTAssertEqual(NoteFileName.finalName(for: "todo.txt"), "todo.txt")
        XCTAssertEqual(NoteFileName.finalName(for: ""), "")
        XCTAssertFalse(NoteFileName.isTooLong(String(repeating: "a", count: 252) + ".md"))
        XCTAssertTrue(NoteFileName.isTooLong(String(repeating: "a", count: 300) + ".md"))
        // Multi-byte characters count by UTF-8 bytes, not characters.
        XCTAssertTrue(NoteFileName.isTooLong(String(repeating: "é", count: 128)))
    }

    func testCommitSuggestionKeepsDottedDateWithoutExtension() {
        XCTAssertEqual(
            CommitMessageSuggester.subject(for: .init(path: "standup 2026.11.07", change: .added)),
            CommitMessageSuggester.subject(for: .init(path: "standup 2026.11.07.md", change: .added))
        )
        XCTAssertFalse(CommitMessageSuggester.message(for: [.init(path: "standup 2026.11.07", change: .added)])
            .hasSuffix("2026.11"))
    }

    func testGitIdentityRejectsControlScalarsBeforeTrimming() {
        for value in Array(UInt32(0)...31) + [127] {
            let control = String(UnicodeScalar(value)!)
            for name in [control + "QA", "QA" + control + "Hidden", "QA" + control] {
                XCTAssertNotNil(GitIdentityValidation.nameIssue(name), "Name control U+\(String(value, radix: 16)) must be rejected")
            }
            for email in [control + "qa@localhost", "qa" + control + "@localhost", "qa@localhost" + control] {
                XCTAssertNotNil(GitIdentityValidation.emailIssue(email), "Email control U+\(String(value, radix: 16)) must be rejected")
                XCTAssertFalse(GitIdentityValidation.isPlausibleEmail(email))
            }
        }
        XCTAssertNil(GitIdentityValidation.nameIssue("  مرحبا 👩‍💻 e\u{301}  "))
        XCTAssertNil(GitIdentityValidation.emailIssue("  qa@localhost  "))
    }

    func testGitIdentityValidation() {
        XCTAssertNil(GitIdentityValidation.emailIssue("you@example.com"))
        XCTAssertNil(GitIdentityValidation.emailIssue("1234+cody@users.noreply.github.com"))
        XCTAssertNil(GitIdentityValidation.emailIssue(""))
        XCTAssertNotNil(GitIdentityValidation.emailIssue("notanemail"))
        // Git accepts dotless hosts; only malformed domains are rejected.
        XCTAssertNil(GitIdentityValidation.emailIssue("a@b"))
        XCTAssertNil(GitIdentityValidation.emailIssue("cody@devbox"))
        XCTAssertNil(GitIdentityValidation.emailIssue("you@localhost"))
        XCTAssertNotNil(GitIdentityValidation.emailIssue("a@"))
        XCTAssertNotNil(GitIdentityValidation.emailIssue("a@.b"))
        XCTAssertNotNil(GitIdentityValidation.emailIssue("a@b."))
        XCTAssertNotNil(GitIdentityValidation.emailIssue("a@b..c"))
        XCTAssertNotNil(GitIdentityValidation.emailIssue("a b@example.com"))
        XCTAssertNotNil(GitIdentityValidation.emailIssue("<a@example.com>"))
        XCTAssertNotNil(GitIdentityValidation.emailIssue("a@example."))
        XCTAssertNil(GitIdentityValidation.nameIssue("Cody Bontecou"))
        XCTAssertNotNil(GitIdentityValidation.nameIssue("QA <bad>"))
        XCTAssertNotNil(GitIdentityValidation.nameIssue("two\nlines"))
    }

    func testPushBytesSanitizerDropsUnreliableAndImplausibleValues() {
        XCTAssertEqual(sanitizedPushBytes(17, reliable: true), 17)
        XCTAssertEqual(sanitizedPushBytes(4_770_000_000, reliable: false), 0)
        XCTAssertEqual(sanitizedPushBytes(-1, reliable: true), 0)
        XCTAssertEqual(sanitizedPushBytes(Int.max, reliable: true), 0)
    }

    func testCloneTargetConflictProtectsOtherVaultsAndForeignRepositories() throws {
        let state = AppState(loadPersistedState: false)
        let docs = AppState.appDocumentsDirectory
        let name = "qa-conflict-\(UUID().uuidString.prefix(8))"
        let existing = RepoConfig(repoURL: "file:///tmp/a.git", branch: "main", authorName: "A", authorEmail: "a@example.com",
                                  vaultFolderName: name)
        let duplicate = RepoConfig(repoURL: "file:///tmp/a.git", branch: "main", authorName: "A", authorEmail: "a@example.com",
                                   vaultFolderName: name)
        let traversal = RepoConfig(repoURL: "file:///tmp/a.git", branch: "main", authorName: "A", authorEmail: "a@example.com",
                                   vaultFolderName: "../Library/\(name)")
        state.repos = [existing, duplicate, traversal]

        XCTAssertTrue(state.isVaultFolderInUse(name))
        XCTAssertEqual(state.availableVaultFolderName(name), "\(name)-2")
        XCTAssertNotNil(state.cloneTargetConflict(try XCTUnwrap(state.vaultURL(for: duplicate.id)), repoID: duplicate.id))
        XCTAssertNotNil(state.cloneTargetConflict(try XCTUnwrap(state.vaultURL(for: traversal.id)), repoID: traversal.id))

        // A lone vault may re-clone over its own partial clone of the same
        // remote, but not over a working copy of a different remote.
        state.repos = [existing]
        let dir = docs.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent(".git/config")
        try "[remote \"origin\"]\n\turl = file:///tmp/a.git\n".write(to: config, atomically: true, encoding: .utf8)
        XCTAssertNil(state.cloneTargetConflict(dir, repoID: existing.id))
        try "[remote \"origin\"]\n\turl = https://example.com/other.git\n".write(to: config, atomically: true, encoding: .utf8)
        XCTAssertNotNil(state.cloneTargetConflict(dir, repoID: existing.id))
    }

    func testCloneTargetKeepsAnyFolderThatIsNotThisVaultsRepository() throws {
        let state = AppState(loadPersistedState: false)
        let fm = FileManager.default
        let name = "qa-keep-\(UUID().uuidString.prefix(8))"
        let vault = RepoConfig(repoURL: "https://github.com/Owner/Notes.git", branch: "main", authorName: "A",
                               authorEmail: "a@example.com", vaultFolderName: name)
        state.repos = [vault]
        let dir = AppState.appDocumentsDirectory.appendingPathComponent(name, isDirectory: true)
        let git = dir.appendingPathComponent(".git", isDirectory: true)
        let config = git.appendingPathComponent("config")
        defer { try? fm.removeItem(at: dir) }
        func reset() throws { try? fm.removeItem(at: dir); try fm.createDirectory(at: dir, withIntermediateDirectories: true) }

        // Missing or empty: safe to clone into.
        XCTAssertNil(state.cloneTargetConflict(dir, repoID: vault.id))
        try reset()
        XCTAssertNil(state.cloneTargetConflict(dir, repoID: vault.id))

        // A plain folder of notes is kept.
        try "hello".write(to: dir.appendingPathComponent("note.md"), atomically: true, encoding: .utf8)
        XCTAssertNotNil(state.cloneTargetConflict(dir, repoID: vault.id))

        // A local repository with no remote but with files is kept.
        try fm.createDirectory(at: git, withIntermediateDirectories: true)
        try "[core]\n\tbare = false\n".write(to: config, atomically: true, encoding: .utf8)
        XCTAssertNotNil(state.cloneTargetConflict(dir, repoID: vault.id))

        // An interrupted clone (only an empty .git) may be replaced, unless it has commits.
        try reset()
        try fm.createDirectory(at: git.appendingPathComponent("refs/heads"), withIntermediateDirectories: true)
        try "[core]\n\tbare = false\n".write(to: config, atomically: true, encoding: .utf8)
        XCTAssertNil(state.cloneTargetConflict(dir, repoID: vault.id))
        try "0123456789012345678901234567890123456789\n".write(to: git.appendingPathComponent("refs/heads/main"), atomically: true, encoding: .utf8)
        XCTAssertNotNil(state.cloneTargetConflict(dir, repoID: vault.id))

        // The same repository in another URL form is still this vault's. With
        // commits it is an intact working copy (issue #50): reconnected by
        // clone, never replaced.
        try reset()
        try fm.createDirectory(at: git.appendingPathComponent("refs/heads"), withIntermediateDirectories: true)
        try "0123456789012345678901234567890123456789\n".write(to: git.appendingPathComponent("refs/heads/main"), atomically: true, encoding: .utf8)
        try "note".write(to: dir.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        for form in ["git@github.com:owner/notes.git", "ssh://git@github.com/owner/notes",
                     "https://cody@github.com/owner/notes/", "https://github.com/OWNER/notes"] {
            try "[remote \"origin\"]\n\turl = \(form)\n".write(to: config, atomically: true, encoding: .utf8)
            XCTAssertEqual(state.cloneTargetAssessment(dir, repoID: vault.id), .existingWorkingCopy, form)
            XCTAssertNotNil(state.cloneTargetConflict(dir, repoID: vault.id), form)
        }
        try "[remote \"origin\"]\n\turl = git@github.com:owner/other.git\n".write(to: config, atomically: true, encoding: .utf8)
        XCTAssertNotNil(state.cloneTargetConflict(dir, repoID: vault.id))
        guard case .conflict = state.cloneTargetAssessment(dir, repoID: vault.id) else {
            return XCTFail("A different repository is never this vault's working copy")
        }
    }
}

// MARK: - Issue #130: HEAD ahead of the working tree after a pull
// Real libgit2, no mocks. A pull must never report "Already up to date" over
// files that an earlier update never checked out, and must never commit them.

private func blobText(repoURL: URL, spec: String) throws -> String? {
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    guard git_repository_open(&repo, repoURL.path) == 0 else { return nil }
    var object: OpaquePointer?
    defer { if let object { git_object_free(object) } }
    guard git_revparse_single(&object, repo, spec) == 0 else { return nil }
    guard let raw = git_blob_rawcontent(object) else { return nil }
    let size = Int(git_blob_rawsize(object))
    return String(data: Data(bytes: raw, count: size), encoding: .utf8)
}

/// Moves refs/heads/main with a reflog message and replaces the index with the
/// target tree, leaving the working tree untouched.
private func moveBranchAndIndexLeavingWorktree(repoURL: URL, sha: String, reflogMessage: String) throws {
    var repo: OpaquePointer?
    defer { if let repo { git_repository_free(repo) } }
    XCTAssertEqual(git_repository_open(&repo, repoURL.path), 0)
    var oid = git_oid()
    XCTAssertEqual(sha.withCString { git_oid_fromstr(&oid, $0) }, 0)
    var ref: OpaquePointer?
    defer { if let ref { git_reference_free(ref) } }
    XCTAssertEqual(git_reference_create(&ref, repo, "refs/heads/main", &oid, 1, reflogMessage), 0)
    var commit: OpaquePointer?, tree: OpaquePointer?, index: OpaquePointer?
    defer {
        if let index { git_index_free(index) }
        if let tree { git_tree_free(tree) }
        if let commit { git_commit_free(commit) }
    }
    XCTAssertEqual(git_commit_lookup(&commit, repo, &oid), 0)
    XCTAssertEqual(git_commit_tree(&tree, commit), 0)
    XCTAssertEqual(git_repository_index(&index, repo), 0)
    XCTAssertEqual(git_index_read_tree(index, tree), 0)
    XCTAssertEqual(git_index_write(index), 0)
}

final class StaleWorktreeAfterPullTests: XCTestCase {
    private struct Fixture {
        let repoURL: URL
        let originURL: URL
        let baseSHA: String
        let remoteSHA: String
        func url(_ path: String) -> URL { repoURL.appendingPathComponent(path) }
        func read(_ path: String) throws -> String { try String(contentsOf: url(path), encoding: .utf8) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
        var service: LocalGitService { LocalGitService(localURL: repoURL) }
    }

    /// base: Note.md="base", Gone.md="gone", .obsidian/workspace-mobile.json="w0"
    /// remote (one commit ahead): Note.md="remote", Added.md="added", Gone.md
    /// deleted and, optionally, workspace-mobile.json="w1".
    private func makeFixture(remoteTouchesWorkspace: Bool) async throws -> Fixture {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-StaleWorktree")
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-StaleWorktree-Origin-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        let setup = LocalGitService(localURL: repoURL)
        try "base\n".write(to: repoURL.appendingPathComponent("Note.md"), atomically: true, encoding: .utf8)
        try "gone\n".write(to: repoURL.appendingPathComponent("Gone.md"), atomically: true, encoding: .utf8)
        try "w0\n".write(to: repoURL.appendingPathComponent(".obsidian/workspace-mobile.json"), atomically: true, encoding: .utf8)
        try await setup.stageAll()
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "remote\n".write(to: repoURL.appendingPathComponent("Note.md"), atomically: true, encoding: .utf8)
        try "added\n".write(to: repoURL.appendingPathComponent("Added.md"), atomically: true, encoding: .utf8)
        try fm.removeItem(at: repoURL.appendingPathComponent("Gone.md"))
        if remoteTouchesWorkspace {
            try "w1\n".write(to: repoURL.appendingPathComponent(".obsidian/workspace-mobile.json"), atomically: true, encoding: .utf8)
        }
        try await setup.stageAll()
        let remoteSHA = try await setup.commitLocal(message: "Remote edit from desktop", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: baseSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try? fm.removeItem(at: repoURL.appendingPathComponent("Added.md"))
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        return Fixture(repoURL: repoURL, originURL: originURL, baseSHA: baseSHA, remoteSHA: remoteSHA)
    }

    private func cleanup(_ f: Fixture) {
        try? FileManager.default.removeItem(at: f.repoURL)
        try? FileManager.default.removeItem(at: f.originURL)
    }

    private func assertCoherentAtRemote(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertEqual(try f.read("Note.md"), "remote\n", file: file, line: line)
        XCTAssertEqual(try f.read("Added.md"), "added\n", file: file, line: line)
        XCTAssertFalse(f.exists("Gone.md"), file: file, line: line)
        let info = try await f.service.repoInfo()
        XCTAssertEqual(info.commitSHA, f.remoteSHA, file: file, line: line)
        XCTAssertEqual(info.statusEntries, [], "index and working tree must equal HEAD", file: file, line: line)
    }

    /// Obsidian Git <= 2.41.x mobile pull: `git.merge` moved the branch, then
    /// `git.checkout` threw. Branch and tracking ref are at the remote commit;
    /// index and files are not. isomorphic-git writes no reflog.
    private func simulateOldObsidianGitPullWithFailedCheckout(_ f: Fixture) throws {
        try setLocalAndRemoteTrackingRefs(repoURL: f.repoURL, localSHA: f.remoteSHA, remoteSHA: f.remoteSHA)
    }

    // MARK: Mechanism A: another client moved the branch

    func testExternalRefMoveIsReportedAsUnfinishedNotUpToDate() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: false)
        defer { cleanup(f) }
        try simulateOldObsidianGitPullWithFailedCheckout(f)

        let execution = try await f.service.executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertEqual(execution.plan.action, .upToDate)
        let pending = try XCTUnwrap(execution.plan.pendingCheckout)
        XCTAssertEqual(pending.baseCommitSHA, f.baseSHA)
        XCTAssertEqual(pending.staleWorktreePaths, ["Added.md", "Gone.md", "Note.md"])
        XCTAssertEqual(pending.staleIndexPaths, ["Added.md", "Gone.md", "Note.md"])
        XCTAssertEqual(pending.localEditPaths, [])

        let result = await RepositoryPullRunner().run(repository: f.service, credentials: "")
        guard case .updatedWithAttention(_, let sha, .workingTreeNotUpdated(let report)) = result else {
            return XCTFail("expected workingTreeNotUpdated, got \(result)")
        }
        XCTAssertEqual(sha, f.remoteSHA)
        XCTAssertEqual(report, pending)
        let callback = await MainActor.run { CallbackURLHandler.mapPullResult(result) }
        XCTAssertEqual(callback.params["updated"], "false")
        XCTAssertEqual(try f.read("Note.md"), "base\n", "detection alone never rewrites files")
    }

    func testFinishUpdateAfterExternalRefMoveRestoresHEADAndClearsTheReport() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: false)
        defer { cleanup(f) }
        try simulateOldObsidianGitPullWithFailedCheckout(f)

        let completion = try await f.service.finishPendingCheckout()
        XCTAssertEqual(completion.restoredPaths, ["Added.md", "Gone.md", "Note.md"])
        XCTAssertEqual(completion.keptLocalPaths, [])
        XCTAssertEqual(completion.remainingStalePaths, [])
        try await assertCoherentAtRemote(f)

        let next = try await f.service.executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertEqual(next.plan.action, .upToDate)
        XCTAssertNil(next.plan.pendingCheckout)
    }

    func testCommitIsRefusedWhileIndexHoldsPrePullVersions() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: false)
        defer { cleanup(f) }
        try simulateOldObsidianGitPullWithFailedCheckout(f)

        do {
            try await f.service.stageAll()
            _ = try await f.service.commitLocal(message: "vault backup", authorName: "Tests", authorEmail: "tests@example.com")
            XCTFail("committing pre-pull versions must be refused")
        } catch LocalGitError.pullNotFinished(let paths) {
            XCTAssertTrue(paths.contains("Note.md"))
        }
        XCTAssertEqual(try referenceTargetSHA(repositoryURL: f.repoURL, name: "refs/heads/main"), f.remoteSHA)
        XCTAssertEqual(try blobText(repoURL: f.repoURL, spec: "HEAD:Note.md"), "remote\n")
    }

    func testFinishUpdateKeepsALocalEditToAnIncomingFile() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: false)
        defer { cleanup(f) }
        try simulateOldObsidianGitPullWithFailedCheckout(f)
        try "phone edit\n".write(to: f.url("Note.md"), atomically: true, encoding: .utf8)

        let plan = try await f.service.executePullOnly(pat: "", expectedBranch: "main").plan
        let pending = try XCTUnwrap(plan.pendingCheckout)
        XCTAssertEqual(pending.localEditPaths, ["Note.md"])
        XCTAssertTrue(pending.staleIndexPaths.contains("Note.md"), "index still holds the pre-pull blob")

        let completion = try await f.service.finishPendingCheckout()
        XCTAssertEqual(completion.keptLocalPaths, ["Note.md"])
        XCTAssertEqual(completion.remainingStalePaths, [])
        XCTAssertEqual(try f.read("Note.md"), "phone edit\n", "a real local edit is never overwritten")
        XCTAssertEqual(try f.read("Added.md"), "added\n")
        let note = try await f.service.repoInfo().statusEntries.first { $0.path == "Note.md" }
        XCTAssertNil(note?.indexStatus, "stale index entry reset to HEAD")
        XCTAssertEqual(note?.workTreeStatus, .modified)

        // Committing the edit is now an ordinary change on top of HEAD.
        try await f.service.stageAll()
        _ = try await f.service.commitLocal(message: "phone edit", authorName: "Tests", authorEmail: "tests@example.com")
        XCTAssertEqual(try blobText(repoURL: f.repoURL, spec: "HEAD:Note.md"), "phone edit\n")
        XCTAssertEqual(try blobText(repoURL: f.repoURL, spec: "HEAD:Added.md"), "added\n")
    }

    // MARK: Mechanism B: GitSync's own fast-forward

    func testOneConflictingIncomingFileNoLongerHoldsBackTheRest() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: true)
        defer { cleanup(f) }
        let wsURL = f.url(".obsidian/workspace-mobile.json")
        let service = LocalGitService(localURL: f.repoURL, pullOnlyBeforeFinalCheckout: {
            // Obsidian rewrites workspace-mobile.json while the pull is running.
            try? "phone layout\n".write(to: wsURL, atomically: true, encoding: .utf8)
        })

        let first = try await service.executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertEqual(first.pullResult?.attention, .localEditsKept(paths: [".obsidian/workspace-mobile.json"]))
        XCTAssertEqual(try f.read("Note.md"), "remote\n", "non-conflicting files are written")
        XCTAssertEqual(try f.read("Added.md"), "added\n")
        XCTAssertFalse(f.exists("Gone.md"))
        XCTAssertEqual(try f.read(".obsidian/workspace-mobile.json"), "phone layout\n", "local bytes preserved")
        XCTAssertFalse(f.exists(".git/\(PendingCheckoutInspector.markerFileName)"))

        let second = try await f.service.executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertEqual(second.plan.action, .upToDate)
        XCTAssertNil(second.plan.pendingCheckout, "a kept local edit is not a pending checkout")
    }

    func testInterruptedGitSyncCheckoutLeavesAMarkerThatTheNextPullFinds() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: false)
        defer { cleanup(f) }
        // State a crash between the ref commit and checkout leaves behind:
        // marker written, branch + index at remote, files at base.
        try moveBranchAndIndexLeavingWorktree(repoURL: f.repoURL, sha: f.remoteSHA, reflogMessage: "test: no hint")
        try setLocalAndRemoteTrackingRefs(repoURL: f.repoURL, localSHA: f.remoteSHA, remoteSHA: f.remoteSHA)
        try "\(f.baseSHA) \(f.remoteSHA)\n".write(
            to: f.url(".git/\(PendingCheckoutInspector.markerFileName)"), atomically: true, encoding: .utf8
        )

        let plan = try await f.service.executePullOnly(pat: "", expectedBranch: "main").plan
        let pending = try XCTUnwrap(plan.pendingCheckout)
        XCTAssertEqual(pending.staleWorktreePaths, ["Added.md", "Gone.md", "Note.md"])
        XCTAssertEqual(pending.staleIndexPaths, [], "index already published at HEAD")

        _ = try await f.service.finishPendingCheckout()
        try await assertCoherentAtRemote(f)
        XCTAssertFalse(f.exists(".git/\(PendingCheckoutInspector.markerFileName)"))
    }

    func testRepositoryAlreadyStuckBeforeThisFixIsFoundFromTheReflog() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: false)
        defer { cleanup(f) }
        // Older GitSync: ref + index moved by "pull: fast-forward", checkout
        // aborted, no marker. Every later pull said "Already up to date".
        try moveBranchAndIndexLeavingWorktree(repoURL: f.repoURL, sha: f.remoteSHA, reflogMessage: "pull: fast-forward")
        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_open(&repo, f.repoURL.path), 0)
        var remoteOID = git_oid()
        XCTAssertEqual(f.remoteSHA.withCString { git_oid_fromstr(&remoteOID, $0) }, 0)
        var remoteRef: OpaquePointer?
        XCTAssertEqual(git_reference_create(&remoteRef, repo, "refs/remotes/origin/main", &remoteOID, 1, "fetch"), 0)
        git_reference_free(remoteRef)
        git_repository_free(repo)

        let plan = try await f.service.executePullOnly(pat: "", expectedBranch: "main").plan
        let pending = try XCTUnwrap(plan.pendingCheckout)
        XCTAssertEqual(pending.baseCommitSHA, f.baseSHA)
        XCTAssertEqual(pending.staleWorktreePaths, ["Added.md", "Gone.md", "Note.md"])

        // Stage-all + commit is refused once the stale files reach the index.
        do {
            try await f.service.stageAll()
            _ = try await f.service.commitLocal(message: "vault backup", authorName: "Tests", authorEmail: "tests@example.com")
            XCTFail("committing pre-pull versions must be refused")
        } catch LocalGitError.pullNotFinished {}

        _ = try await f.service.finishPendingCheckout()
        try await assertCoherentAtRemote(f)
    }

    // MARK: Controls

    func testCleanPullLeavesIndexAndWorktreeEqualToHEAD() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: true)
        defer { cleanup(f) }
        let result = try await f.service.executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertNil(result.pullResult?.attention)
        XCTAssertEqual(try f.read(".obsidian/workspace-mobile.json"), "w1\n")
        try await assertCoherentAtRemote(f)
        XCTAssertFalse(f.exists(".git/\(PendingCheckoutInspector.markerFileName)"))
    }

    func testDirtyFileNotTouchedByIncomingDoesNotBlockCheckout() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: false)
        defer { cleanup(f) }
        let wsURL = f.url(".obsidian/workspace-mobile.json")
        let service = LocalGitService(localURL: f.repoURL, pullOnlyBeforeFinalCheckout: {
            try? "phone layout\n".write(to: wsURL, atomically: true, encoding: .utf8)
        })
        let result = try await service.executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertNil(result.pullResult?.attention)
        XCTAssertEqual(try f.read("Note.md"), "remote\n")
        XCTAssertEqual(try f.read(".obsidian/workspace-mobile.json"), "phone layout\n")
    }

    func testDirtyWorkspaceAtPlanTimeIsStillReportedAsBlocked() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: false)
        defer { cleanup(f) }
        try "phone layout\n".write(to: f.url(".obsidian/workspace-mobile.json"), atomically: true, encoding: .utf8)
        let result = try await f.service.executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertEqual(result.plan.action, .blockedByLocalChanges)
        XCTAssertNil(result.plan.pendingCheckout)
        XCTAssertEqual(try f.read("Note.md"), "base\n")
    }

    func testEditingAFileBackToAnOlderVersionIsNotMistakenForAStaleCheckout() async throws {
        let f = try await makeFixture(remoteTouchesWorkspace: false)
        defer { cleanup(f) }
        _ = try await f.service.executePullOnly(pat: "", expectedBranch: "main")
        try await assertCoherentAtRemote(f)
        // The user commits on top, then edits Note.md back to the exact
        // pre-pull text. The latest branch update is a commit, so this is a
        // local edit, not an unfinished pull.
        try "new\n".write(to: f.url("New.md"), atomically: true, encoding: .utf8)
        try await f.service.stageAll()
        let commitSHA = try await f.service.commitLocal(message: "phone", authorName: "Tests", authorEmail: "tests@example.com")
        try setLocalAndRemoteTrackingRefs(repoURL: f.repoURL, localSHA: commitSHA, remoteSHA: commitSHA)
        try "base\n".write(to: f.url("Note.md"), atomically: true, encoding: .utf8)

        let plan = try await f.service.executePullOnly(pat: "", expectedBranch: "main").plan
        XCTAssertEqual(plan.action, .upToDate)
        XCTAssertNil(plan.pendingCheckout)
        try await f.service.stageAll()
        _ = try await f.service.commitLocal(message: "deliberate revert", authorName: "Tests", authorEmail: "tests@example.com")
        XCTAssertEqual(try blobText(repoURL: f.repoURL, spec: "HEAD:Note.md"), "base\n")
    }

    // MARK: AppState presentation

    @MainActor
    func testAppStateRebasePullSurfacesCheckoutAttentionInsteadOfSuccess() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let newCommit = "abababababababababababababababababababab"
        let attention = PullPostUpdateAttention.checkoutIncomplete(message: "Inbox.md changed during checkout")
        fixture.repository.pullPlanResult = PullPlan(
            action: .fastForward, branch: "main",
            localCommitSHA: fixture.repoConfig.gitState.commitSHA, remoteCommitSHA: newCommit,
            hasLocalChanges: false, aheadBy: 0, behindBy: 1
        )
        fixture.repository.pullResult = .success(LocalPullResult(updated: true, newCommitSHA: newCommit, attention: attention))
        let state = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            reposFileURL: fixture.rootURL.appendingPathComponent("repos.json"),
            loadPersistedState: false
        )
        state.repos = [fixture.repoConfig]

        _ = await state.pullWithRebase(repoID: fixture.repoConfig.id, showsProgressDelay: false)

        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .checkoutIncomplete)
        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.message, attention.localizedDescription)
    }

    @MainActor
    func testAppStateUpToDatePlanWithPendingCheckoutOffersFinishUpdate() async throws {
        let fixture = try GitFixtureFactory.make(state: .clean)
        defer { fixture.cleanup() }
        let sha = fixture.repoConfig.gitState.commitSHA
        let report = PendingCheckoutReport(
            baseCommitSHA: "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd", headCommitSHA: sha,
            staleWorktreePaths: ["Inbox.md"], staleIndexPaths: [], localEditPaths: []
        )
        fixture.repository.pullPlanResult = PullPlan(
            action: .upToDate, branch: "main", localCommitSHA: sha, remoteCommitSHA: sha,
            hasLocalChanges: false, aheadBy: 0, behindBy: 0, pendingCheckout: report
        )
        let state = AppState(
            gitRepositoryFactory: { _ in fixture.repository },
            reposFileURL: fixture.rootURL.appendingPathComponent("repos.json"),
            loadPersistedState: false
        )
        state.repos = [fixture.repoConfig]

        let result = await state.pullOnly(repoID: fixture.repoConfig.id, showsProgressDelay: false)
        XCTAssertEqual(result, .updatedWithAttention(branch: "main", commitSHA: sha, attention: .workingTreeNotUpdated(report)))
        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .workingTreeBehind)
        XCTAssertNotEqual(state.syncProgress, String(localized: "Already up to date!"))
        // No "Pulled N changes" toast: nothing was pulled (found in Argent QA).
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(state.currentToast)

        _ = await state.pullWithRebase(repoID: fixture.repoConfig.id, showsProgressDelay: false)
        XCTAssertEqual(state.pullOutcomeByRepo[fixture.repoConfig.id]?.kind, .workingTreeBehind)
    }
}

/// Issue #180: pull failed with "Lock HEAD for fast-forward: failed to lock
/// file". Ref locks are retried briefly, this app's own leftover locks are
/// cleaned up, and a foreign lock is reported with its full path and reason.
final class Issue180RefLockTests: XCTestCase {
    private struct Fixture {
        let repoURL: URL
        let originURL: URL
        let baseSHA: String
        let remoteSHA: String
        var gitDir: URL { repoURL.appendingPathComponent(".git", isDirectory: true) }

        func cleanup() {
            try? FileManager.default.removeItem(at: repoURL)
            try? FileManager.default.removeItem(at: originURL)
        }
    }

    /// A clean clone whose remote is one commit ahead: a plain fast-forward.
    private func makeFastForwardFixture(_ name: String) async throws -> Fixture {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-\(name)")
        let originURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-\(name)-Origin-\(UUID().uuidString)", isDirectory: true
        )
        let setup = LocalGitService(localURL: repoURL)
        let fileURL = repoURL.appendingPathComponent("README.md")
        try "base\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        let baseSHA = try await setup.commitLocal(message: "Base", authorName: "Tests", authorEmail: "tests@example.com")
        try "remote\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try await setup.stage(path: "README.md")
        let remoteSHA = try await setup.commitLocal(message: "Remote", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: baseSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")
        return Fixture(repoURL: repoURL, originURL: originURL, baseSHA: baseSHA, remoteSHA: remoteSHA)
    }

    private func gitDirPath(_ fixture: Fixture) throws -> String {
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        XCTAssertEqual(git_repository_open(&repo, fixture.repoURL.path), 0)
        let path = String(cString: try XCTUnwrap(git_repository_path(repo)))
        return path.hasSuffix("/") ? path : path + "/"
    }

    /// Without `recordedPath` the entry holds the absolute path, as earlier
    /// builds wrote it. `installID` defaults to this install's; pass nil for
    /// an entry from a pre-release build, which counts as another install's.
    private func journalEntry(
        forFileAt path: String,
        session: String,
        recordedPath: String? = nil,
        installID: String? = GitOwnLockJournal.installID
    ) throws -> GitOwnLockJournal.Entry {
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0, path)
        return GitOwnLockJournal.Entry(
            session: session,
            pid: 1,
            path: recordedPath ?? path,
            device: Int64(info.st_dev),
            inode: UInt64(info.st_ino),
            birthSeconds: Int(info.st_birthtimespec.tv_sec),
            birthNanoseconds: Int(info.st_birthtimespec.tv_nsec),
            installID: installID
        )
    }

    private func readJournal(gitDir: String) throws -> [GitOwnLockJournal.Entry] {
        let data = try Data(contentsOf: URL(fileURLWithPath: gitDir + GitOwnLockJournal.fileName))
        return try JSONDecoder().decode([GitOwnLockJournal.Entry].self, from: data)
    }

    private func writeJournal(_ entries: [GitOwnLockJournal.Entry], gitDir: String) throws {
        try JSONEncoder().encode(entries)
            .write(to: URL(fileURLWithPath: gitDir + GitOwnLockJournal.fileName))
    }

    private func assertNoLockFiles(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        let fm = FileManager.default
        for relative in ["HEAD.lock", "refs/heads/main.lock", "index.lock", GitOwnLockJournal.fileName] {
            XCTAssertFalse(fm.fileExists(atPath: fixture.gitDir.appendingPathComponent(relative).path),
                           "\(relative) must not be left behind", file: file, line: line)
        }
    }

    func testFastForwardRemovesOwnLocksLeftByCrashedRun() async throws {
        let fixture = try await makeFastForwardFixture("Issue180CrashedRun")
        defer { fixture.cleanup() }
        let gitDir = try gitDirPath(fixture)
        // What a fast-forward killed mid-checkout leaves: all three locks,
        // recorded by an earlier run of the app.
        var entries: [GitOwnLockJournal.Entry] = []
        for relative in ["HEAD.lock", "refs/heads/main.lock", "index.lock"] {
            let path = gitDir + relative
            try Data("interrupted\n".utf8).write(to: URL(fileURLWithPath: path))
            entries.append(try journalEntry(forFileAt: path, session: "earlier-run"))
        }
        try writeJournal(entries, gitDir: gitDir)

        let execution = try await LocalGitService(localURL: fixture.repoURL)
            .executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(execution.plan.action, .fastForward)
        XCTAssertEqual(execution.pullResult?.updated, true)
        XCTAssertEqual(execution.pullResult?.newCommitSHA, fixture.remoteSHA)
        let info = try await LocalGitService(localURL: fixture.repoURL).repoInfo()
        XCTAssertEqual(info.commitSHA, fixture.remoteSHA)
        assertNoLockFiles(fixture)
    }

    /// The status query runs without the repository lease, so it never
    /// removes anything: it hides the app's own stale lock (the next Git
    /// operation removes it under the lease) and shows a foreign one.
    func testLockStatusHidesOwnStaleLockWithoutRemovingIt() async throws {
        let fixture = try await makeFastForwardFixture("Issue180LockStatus")
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let gitDir = try gitDirPath(fixture)
        let headLock = gitDir + "HEAD.lock"
        let branchLock = gitDir + "refs/heads/main.lock"
        try Data().write(to: URL(fileURLWithPath: headLock))
        try Data().write(to: URL(fileURLWithPath: branchLock))
        let headEntry = try journalEntry(forFileAt: headLock, session: "earlier-run")
        let branchEntry = try journalEntry(forFileAt: branchLock, session: "earlier-run")
        // Someone else re-created the branch lock after the crash: a different
        // file at the recorded path, which must never be removed for them.
        try fm.removeItem(atPath: branchLock)
        try Data("foreign\n".utf8).write(to: URL(fileURLWithPath: branchLock))
        try writeJournal([headEntry, branchEntry], gitDir: gitDir)

        let status = await LocalGitService(localURL: fixture.repoURL).indexLockStatus()

        XCTAssertTrue(fm.fileExists(atPath: headLock), "A status query never removes a lock")
        XCTAssertEqual(try readJournal(gitDir: gitDir), [headEntry, branchEntry], "nor rewrites the journal")
        XCTAssertEqual(status?.fileName, "main.lock", "Only the foreign lock is shown to the user")

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [headLock])
        XCTAssertTrue(fm.fileExists(atPath: branchLock), "A replaced lock file is someone else's")
    }

    /// The Git tab hides the app's own stale locks, so every leased
    /// operation must clear them, not only a pull: a branch switch after a
    /// crashed fast-forward would otherwise fail with no Remove Lock card.
    func testEveryLeasedOperationClearsOwnStaleLocksFirst() async throws {
        let fixture = try await makeFastForwardFixture("Issue180LeasedRecovery")
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let gitDir = try gitDirPath(fixture)
        var entries: [GitOwnLockJournal.Entry] = []
        for relative in ["HEAD.lock", "refs/heads/main.lock", "index.lock"] {
            let path = gitDir + relative
            try Data("interrupted\n".utf8).write(to: URL(fileURLWithPath: path))
            entries.append(try journalEntry(forFileAt: path, session: "earlier-run", recordedPath: relative))
        }
        try writeJournal(entries, gitDir: gitDir)
        let status = await LocalGitService(localURL: fixture.repoURL).indexLockStatus()
        XCTAssertNil(status, "Own stale locks are hidden from the Git tab")

        // Creating and switching branches take no journalled lock of their own.
        let serialized = SerializedGitRepository(
            base: LocalGitService(localURL: fixture.repoURL), localURL: fixture.repoURL
        )
        try await serialized.createBranch(name: "feature")
        try await serialized.switchBranch(name: "feature")

        for relative in ["HEAD.lock", "refs/heads/main.lock", "index.lock", GitOwnLockJournal.fileName] {
            XCTAssertFalse(fm.fileExists(atPath: gitDir + relative), "\(relative) must be cleared")
        }
        let info = try await LocalGitService(localURL: fixture.repoURL).repoInfo()
        XCTAssertEqual(info.branch, "feature")
    }

    /// A lock that recovery could not remove must not stay hidden: the pull
    /// error tells the user to remove it from the Git tab.
    func testOwnStaleLockIsShownOnceRecoveryFailsToRemoveIt() async throws {
        let fixture = try await makeFastForwardFixture("Issue180FailedRecovery")
        let fm = FileManager.default
        let gitDir = try gitDirPath(fixture)
        let headsDir = gitDir + "refs/heads"
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: headsDir)
            fixture.cleanup()
        }
        let branchLock = gitDir + "refs/heads/main.lock"
        try Data("interrupted\n".utf8).write(to: URL(fileURLWithPath: branchLock))
        let entry = try journalEntry(forFileAt: branchLock, session: "earlier-run",
                                     recordedPath: "refs/heads/main.lock")
        try writeJournal([entry], gitDir: gitDir)
        let hidden = await LocalGitService(localURL: fixture.repoURL).indexLockStatus()
        XCTAssertNil(hidden, "Hidden while recovery may still remove it")

        // The lock can't be unlinked from a read-only folder.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: headsDir)
        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [])
        XCTAssertTrue(fm.fileExists(atPath: branchLock))
        XCTAssertEqual(try readJournal(gitDir: gitDir), [entry], "The entry stays for a later retry")

        let shown = await LocalGitService(localURL: fixture.repoURL).indexLockStatus()
        XCTAssertEqual(shown?.fileName, "main.lock", "The user must get the Remove Lock card")

        // Once recovery succeeds, it is gone for good.
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: headsDir)
        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [branchLock])
        let cleared = await LocalGitService(localURL: fixture.repoURL).indexLockStatus()
        XCTAssertNil(cleared)
    }

    /// On a device the vault URL starts `/var/mobile/...` while libgit2
    /// reports `/private/var/mobile/...`. The lease-time recovery builds its
    /// path from the vault URL, the Git tab from libgit2; a failed removal
    /// must still surface. A symlinked vault path stands in for `/var`.
    func testFailedRecoveryThroughSymlinkedVaultPathIsShown() async throws {
        let fixture = try await makeFastForwardFixture("Issue180SymlinkedRecovery")
        let fm = FileManager.default
        let gitDir = try gitDirPath(fixture)
        let headsDir = gitDir + "refs/heads"
        let alias = fm.temporaryDirectory.appendingPathComponent("Issue180Alias-\(UUID().uuidString)")
        try fm.createSymbolicLink(at: alias, withDestinationURL: fixture.repoURL)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: headsDir)
            try? fm.removeItem(at: alias)
            fixture.cleanup()
        }
        let branchLock = gitDir + "refs/heads/main.lock"
        try Data("interrupted\n".utf8).write(to: URL(fileURLWithPath: branchLock))
        let entry = try journalEntry(forFileAt: branchLock, session: "earlier-run",
                                     recordedPath: "refs/heads/main.lock")
        try writeJournal([entry], gitDir: gitDir)

        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: headsDir)
        LocalGitService.recoverOwnStaleLocks(localURL: alias)
        XCTAssertTrue(fm.fileExists(atPath: branchLock))

        let shown = await LocalGitService(localURL: fixture.repoURL).indexLockStatus()
        XCTAssertEqual(shown?.fileName, "main.lock", "The user must get the Remove Lock card")
        let shownViaAlias = await LocalGitService(localURL: alias).indexLockStatus()
        XCTAssertEqual(shownViaAlias?.fileName, "main.lock")

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: headsDir)
        LocalGitService.recoverOwnStaleLocks(localURL: alias)
        XCTAssertFalse(fm.fileExists(atPath: branchLock))
    }

    func testFastForwardReportsForeignHEADLockWithPathAndReason() async throws {
        let fixture = try await makeFastForwardFixture("Issue180ForeignLock")
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let gitDir = try gitDirPath(fixture)
        let headLock = gitDir + "HEAD.lock"
        try Data().write(to: URL(fileURLWithPath: headLock))
        let created = Date().addingTimeInterval(-600)
        try fm.setAttributes([.creationDate: created, .modificationDate: created], ofItemAtPath: headLock)

        do {
            _ = try await LocalGitService(localURL: fixture.repoURL).executePullOnly(pat: "", expectedBranch: "main")
            XCTFail("A HEAD.lock held by another Git client must stop the fast-forward")
        } catch LocalGitError.lockFileUnavailable(let path, let existedSince, _) {
            XCTAssertEqual(path, headLock)
            let since = try XCTUnwrap(existedSince, "The reason says the lock file already exists")
            XCTAssertEqual(since.timeIntervalSince1970, created.timeIntervalSince1970, accuracy: 2,
                           "The message reports the lock file's real creation time")
            let message = LocalGitError.lockFileUnavailable(path: path, existedSince: existedSince, reason: "")
                .localizedDescription
            XCTAssertTrue(message.contains("Could not lock .git/HEAD.lock:"), message)
            XCTAssertFalse(message.contains(headLock), "The message shows the path from .git on: \(message)")
            XCTAssertTrue(message.contains("already exists"), message)
            let relative = since.formatted(.relative(presentation: .named))
            XCTAssertTrue(message.contains("(created \(relative))"), message)
            XCTAssertFalse(relative.contains("now"), "A 10-minute-old lock must not read as just created: \(relative)")
        }
        XCTAssertTrue(fm.fileExists(atPath: headLock), "A lock without a journal entry is never removed automatically")
        XCTAssertFalse(fm.fileExists(atPath: gitDir + "refs/heads/main.lock"))
        XCTAssertFalse(fm.fileExists(atPath: gitDir + "index.lock"))
        XCTAssertFalse(fm.fileExists(atPath: gitDir + GitOwnLockJournal.fileName))
        let head = try referenceTargetSHA(repositoryURL: fixture.repoURL, name: "refs/heads/main")
        XCTAssertEqual(head, fixture.baseSHA)

        // The typed pull result carries the same path for the UI.
        let result = await RepositoryPullRunner().run(
            repository: LocalGitService(localURL: fixture.repoURL), credentials: "", expectedBranch: "main"
        )
        guard case .failed(let message) = result else {
            return XCTFail("Expected a failed pull, got \(result)")
        }
        XCTAssertTrue(message.contains(".git/HEAD.lock"), message)
    }

    func testFastForwardReportsForeignIndexLockWithPath() async throws {
        let fixture = try await makeFastForwardFixture("Issue180ForeignIndexLock")
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let indexLock = try gitDirPath(fixture) + "index.lock"
        try Data().write(to: URL(fileURLWithPath: indexLock))

        do {
            _ = try await LocalGitService(localURL: fixture.repoURL).executePullOnly(pat: "", expectedBranch: "main")
            XCTFail("An index.lock held by another Git client must stop the fast-forward")
        } catch LocalGitError.lockFileUnavailable(let path, let existedSince, _) {
            XCTAssertEqual(path, indexLock)
            XCTAssertNotNil(existedSince)
            let message = LocalGitError.lockFileUnavailable(path: path, existedSince: existedSince, reason: "")
                .localizedDescription
            XCTAssertTrue(message.contains("Could not lock .git/index.lock:"), message)
        }
        XCTAssertTrue(fm.fileExists(atPath: indexLock), "A foreign index.lock is never removed automatically")
        XCTAssertFalse(fm.fileExists(atPath: fixture.gitDir.appendingPathComponent("HEAD.lock").path))
        XCTAssertFalse(fm.fileExists(atPath: fixture.gitDir.appendingPathComponent("refs/heads/main.lock").path))
        let head = try referenceTargetSHA(repositoryURL: fixture.repoURL, name: "refs/heads/main")
        XCTAssertEqual(head, fixture.baseSHA)
    }

    /// A lock that can't be created for another reason (read-only or
    /// permission-restricted folder) names the lock path and the OS error.
    func testIndexLockPermissionFailureNamesPathAndReason() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-Issue180IndexPermission")
        let gitDir = repoURL.appendingPathComponent(".git", isDirectory: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gitDir.path)
            try? fm.removeItem(at: repoURL)
        }
        try "note\n".write(to: repoURL.appendingPathComponent("Note.md"), atomically: true, encoding: .utf8)
        let gitDirPath = gitDir.path
        let service = LocalGitService(localURL: repoURL, stageAllBeforeWrite: {
            try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: gitDirPath)
        })

        do {
            try await service.stageAll()
            XCTFail("Creating index.lock in a read-only Git directory must fail")
        } catch LocalGitError.lockFileUnavailable(let path, let existedSince, let reason) {
            XCTAssertEqual(URL(fileURLWithPath: path).resolvingSymlinksInPath(),
                           gitDir.appendingPathComponent("index.lock").resolvingSymlinksInPath())
            XCTAssertNil(existedSince, "The lock did not exist; the reason is the OS error")
            XCTAssertEqual(reason, localizedLockFailureReason(errno: EACCES))
            let message = LocalGitError.lockFileUnavailable(path: path, existedSince: nil, reason: reason)
                .localizedDescription
            XCTAssertTrue(message.contains("Could not lock .git/index.lock: \(reason)"), message)
        }
    }

    func testVanishedLockIsNotReportedAsJustCreated() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncMD-Issue180-\(UUID().uuidString)/HEAD.lock").path
        let error = gitHeldLockError(path: missing, reason: "lock released")
        guard case .lockFileUnavailable(let path, let existedSince, _) = error else {
            return XCTFail("Unexpected error \(error)")
        }
        XCTAssertEqual(path, missing)
        XCTAssertNil(existedSince, "No creation time is claimed for a lock that is gone")
        XCTAssertEqual(error.localizedDescription, "Could not lock \(missing): lock released")
    }

    func testLockPathIsShownFromTheGitFolder() {
        let container = "/private/var/mobile/Containers/Data/Application/0000/Documents/vault"
        XCTAssertEqual(LocalGitError.displayLockPath(container + "/.git/HEAD.lock"), ".git/HEAD.lock")
        XCTAssertEqual(LocalGitError.displayLockPath(container + "/.git/refs/heads/feature/x.lock"),
                       ".git/refs/heads/feature/x.lock")
        XCTAssertEqual(LocalGitError.displayLockPath(container + "/.git/worktrees/wt/HEAD.lock"),
                       ".git/worktrees/wt/HEAD.lock")
        // A Git directory that isn't a .git folder keeps the full path.
        XCTAssertEqual(LocalGitError.displayLockPath("/srv/repo.git/HEAD.lock"), "/srv/repo.git/HEAD.lock")
    }

    func testFastForwardWaitsForBrieflyHeldBranchLock() async throws {
        let fixture = try await makeFastForwardFixture("Issue180BriefLock")
        defer { fixture.cleanup() }
        let branchLock = try gitDirPath(fixture) + "refs/heads/main.lock"
        try Data().write(to: URL(fileURLWithPath: branchLock))
        let releaser = Task.detached {
            try? await Task.sleep(for: .milliseconds(500))
            try? FileManager.default.removeItem(atPath: branchLock)
        }

        let execution = try await LocalGitService(localURL: fixture.repoURL)
            .executePullOnly(pat: "", expectedBranch: "main")
        await releaser.value

        XCTAssertEqual(execution.pullResult?.updated, true)
        XCTAssertEqual(execution.pullResult?.newCommitSHA, fixture.remoteSHA)
        assertNoLockFiles(fixture)
    }

    func testOverlappingPullsAreSerializedAndLeaveNoLocks() async throws {
        let fixture = try await makeFastForwardFixture("Issue180Overlap")
        defer { fixture.cleanup() }
        let coordinator = RepositoryOperationCoordinator()
        let first = SerializedGitRepository(
            base: LocalGitService(localURL: fixture.repoURL), localURL: fixture.repoURL, coordinator: coordinator
        )
        let second = SerializedGitRepository(
            base: LocalGitService(localURL: fixture.repoURL), localURL: fixture.repoURL, coordinator: coordinator
        )

        async let a = RepositoryPullRunner().run(repository: first, credentials: "", expectedBranch: "main")
        async let b = RepositoryPullRunner().run(repository: second, credentials: "", expectedBranch: "main")
        let results = await [a, b]

        for result in results {
            XCTAssertTrue(result.completedWithoutAttention, "Overlapping pulls must both finish: \(result)")
            XCTAssertEqual(result.newCommitSHA, fixture.remoteSHA)
        }
        XCTAssertEqual(results.filter { if case .updated = $0 { true } else { false } }.count, 1)
        assertNoLockFiles(fixture)
    }

    /// iOS can move the app's data container after an update. Entries hold
    /// paths relative to the Git directory, so locks a killed pull left
    /// behind are still cleared at the repository's new path.
    func testMovedRepositoryStillClearsRecordedLocks() async throws {
        let fixture = try await makeFastForwardFixture("Issue180MovedRepo")
        let fm = FileManager.default
        let movedURL = fm.temporaryDirectory.appendingPathComponent(
            "SyncMD-Issue180MovedRepo-New-\(UUID().uuidString)", isDirectory: true
        )
        defer {
            fixture.cleanup()
            try? fm.removeItem(at: movedURL)
        }
        let oldGitDir = try gitDirPath(fixture)
        var entries: [GitOwnLockJournal.Entry] = []
        for relative in ["HEAD.lock", "refs/heads/main.lock", "index.lock"] {
            let path = oldGitDir + relative
            try Data("interrupted\n".utf8).write(to: URL(fileURLWithPath: path))
            entries.append(try journalEntry(forFileAt: path, session: "earlier-run",
                                            recordedPath: relative, installID: GitOwnLockJournal.installID))
        }
        try writeJournal(entries, gitDir: oldGitDir)

        try fm.moveItem(at: fixture.repoURL, to: movedURL)
        let moved = Fixture(repoURL: movedURL, originURL: fixture.originURL,
                            baseSHA: fixture.baseSHA, remoteSHA: fixture.remoteSHA)
        XCTAssertTrue(fm.fileExists(atPath: moved.gitDir.appendingPathComponent("HEAD.lock").path))

        let execution = try await LocalGitService(localURL: movedURL).executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(execution.pullResult?.updated, true)
        XCTAssertEqual(execution.pullResult?.newCommitSHA, fixture.remoteSHA)
        assertNoLockFiles(moved)
    }

    /// A vault in a synced folder shares its journal between devices. Another
    /// device's entry is neither acted on nor dropped, even when its file
    /// matches, because that device may still hold the lock.
    func testOtherDevicesJournalEntriesAreLeftUntouched() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180OtherDevice-\(UUID().uuidString)/", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let gitDir = dir.path + "/"
        let headLock = gitDir + "HEAD.lock"
        try Data().write(to: URL(fileURLWithPath: headLock))
        let other = try journalEntry(forFileAt: headLock, session: "other-device-session",
                                     recordedPath: "HEAD.lock", installID: "other-device")
        try writeJournal([other], gitDir: gitDir)

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [])
        XCTAssertTrue(fm.fileExists(atPath: headLock), "Another device's lock is not removed")
        XCTAssertEqual(try readJournal(gitDir: gitDir), [other], "Another device's entry stays in the journal")

        // This device's own locked section records and releases its locks
        // without rewriting the other device's entry.
        let section = GitOwnLockJournal.Section(gitDir: gitDir)
        let indexLock = gitDir + "index.lock"
        try Data().write(to: URL(fileURLWithPath: indexLock))
        section.record(lockPath: indexLock)
        let during = try readJournal(gitDir: gitDir)
        XCTAssertEqual(during.first, other)
        XCTAssertEqual(during.last?.path, "index.lock", "This install records paths relative to the Git directory")
        XCTAssertEqual(during.last?.installID, GitOwnLockJournal.installID)
        section.end()

        XCTAssertFalse(fm.fileExists(atPath: indexLock))
        XCTAssertTrue(fm.fileExists(atPath: headLock))
        XCTAssertEqual(try readJournal(gitDir: gitDir), [other])
    }

    /// No shipped build writes entries without an install ID. One synced in
    /// from a pre-release build must not let this device remove the lock; the
    /// entry is only pruned once its lock file is gone.
    func testJournalEntriesWithoutInstallIDCountAsAnotherInstalls() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180NoInstallID-\(UUID().uuidString)/", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let gitDir = dir.path + "/"
        let headLock = gitDir + "HEAD.lock"
        try Data().write(to: URL(fileURLWithPath: headLock))
        let entry = try journalEntry(forFileAt: headLock, session: "earlier-run", recordedPath: "HEAD.lock", installID: nil)
        try writeJournal([entry], gitDir: gitDir)

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [])
        XCTAssertEqual(GitOwnLockJournal.staleOwnLockPaths(gitDir: gitDir), [])
        XCTAssertTrue(fm.fileExists(atPath: headLock), "A lock with an ID-less entry is not removed")
        XCTAssertEqual(try readJournal(gitDir: gitDir), [entry])

        try fm.removeItem(atPath: headLock)
        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [])
        XCTAssertFalse(fm.fileExists(atPath: gitDir + GitOwnLockJournal.fileName),
                       "Once its lock is gone the ID-less entry is pruned")
    }

    /// A busy-lock retry runs inside the caller's own section. That section
    /// must not stop it from clearing a lock an earlier section of this same
    /// run leaked, and must keep the locks the section itself holds.
    func testRecoveryInsideASectionClearsALeakFromEarlierInThisRun() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180SameRunLeak-\(UUID().uuidString)/", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let gitDir = dir.path + "/"
        let leaked = gitDir + "HEAD.lock"
        try Data().write(to: URL(fileURLWithPath: leaked))
        try writeJournal([try journalEntry(forFileAt: leaked, session: GitOwnLockJournal.sessionID,
                                           recordedPath: "HEAD.lock")], gitDir: gitDir)

        let section = GitOwnLockJournal.Section(gitDir: gitDir, recover: false)
        defer { section.end() }
        let held = gitDir + "index.lock"
        try Data().write(to: URL(fileURLWithPath: held))
        section.record(lockPath: held)

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [],
                       "Without `excluding`, an open section of this run keeps its entries")
        let removed = GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir, excluding: section)
        XCTAssertEqual(removed.map { ($0 as NSString).lastPathComponent }, ["HEAD.lock"])
        XCTAssertFalse(fm.fileExists(atPath: leaked))
        XCTAssertTrue(fm.fileExists(atPath: held), "The caller's own lock is kept")
        XCTAssertEqual(try readJournal(gitDir: gitDir).map(\.path), ["index.lock"])

        // Another open section of this run still holds recovery back.
        let other = GitOwnLockJournal.Section(gitDir: gitDir, recover: false)
        defer { other.end() }
        try Data().write(to: URL(fileURLWithPath: leaked))
        try writeJournal(try readJournal(gitDir: gitDir) + [try journalEntry(
            forFileAt: leaked, session: GitOwnLockJournal.sessionID, recordedPath: "HEAD.lock")], gitDir: gitDir)
        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir, excluding: section), [])
        XCTAssertTrue(fm.fileExists(atPath: leaked))
    }

    func testLockJournalSectionRemovesOnlyItsOwnLeakedLock() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180Journal-\(UUID().uuidString)/", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let gitDir = dir.path + "/"
        let leaked = gitDir + "HEAD.lock"
        let replaced = gitDir + "index.lock"

        let section = GitOwnLockJournal.Section(gitDir: gitDir)
        try Data().write(to: URL(fileURLWithPath: leaked))
        try Data().write(to: URL(fileURLWithPath: replaced))
        section.record(lockPath: leaked)
        section.record(lockPath: replaced)
        XCTAssertTrue(fm.fileExists(atPath: gitDir + GitOwnLockJournal.fileName))
        // While the section is open its locks are in use, never stale.
        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [])
        XCTAssertTrue(fm.fileExists(atPath: leaked))

        try fm.removeItem(atPath: replaced)
        try Data("another writer\n".utf8).write(to: URL(fileURLWithPath: replaced))
        section.end()

        XCTAssertFalse(fm.fileExists(atPath: leaked), "A lock the section leaked is removed when it ends")
        XCTAssertTrue(fm.fileExists(atPath: replaced), "A file another writer created is kept")
        XCTAssertFalse(fm.fileExists(atPath: gitDir + GitOwnLockJournal.fileName))
    }

    /// The fast-forward swaps the new index in and leaves the old index at
    /// `index.lock`. If iOS kills the app before the pull finishes, that file
    /// must still match its journal entry so the next run removes it.
    func testIndexLockIsRecordedAgainAfterIndexSwap() async throws {
        let fixture = try await makeFastForwardFixture("Issue180IndexSwap")
        defer { fixture.cleanup() }
        let gitDir = try gitDirPath(fixture)
        let indexLock = gitDir + "index.lock"
        nonisolated(unsafe) var matchedAfterSwap: Bool?
        let service = LocalGitService(localURL: fixture.repoURL, pullOnlyBeforeFinalCheckout: {
            // Between the index swap and finalize: where a kill leaves index.lock.
            guard let data = FileManager.default.contents(atPath: gitDir + GitOwnLockJournal.fileName),
                  let entries = try? JSONDecoder().decode([GitOwnLockJournal.Entry].self, from: data),
                  let entry = entries.first(where: { $0.path == "index.lock" }) else {
                matchedAfterSwap = false
                return
            }
            var info = stat()
            guard lstat(indexLock, &info) == 0 else { matchedAfterSwap = false; return }
            matchedAfterSwap = entry.inode == UInt64(info.st_ino)
                && entry.birthSeconds == Int(info.st_birthtimespec.tv_sec)
                && entry.birthNanoseconds == Int(info.st_birthtimespec.tv_nsec)
        })

        let execution = try await service.executePullOnly(pat: "", expectedBranch: "main")

        XCTAssertEqual(execution.pullResult?.updated, true)
        XCTAssertEqual(matchedAfterSwap, true, "The swapped-in index.lock must match its journal entry")
        assertNoLockFiles(fixture)
    }

    /// A journal iCloud has only partly synced (or a newer build wrote) can't
    /// be decoded. It must be left as it is, not rewritten as if it were empty,
    /// or other devices' entries are lost.
    func testUndecodableJournalIsNotRewritten() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180BadJournal-\(UUID().uuidString)/", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let gitDir = dir.path + "/"
        let journalURL = URL(fileURLWithPath: gitDir + GitOwnLockJournal.fileName)
        let partial = Data(#"[{"session":"other","pid":1,"path":"HEAD.lo"#.utf8)
        try partial.write(to: journalURL)

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [])
        let section = GitOwnLockJournal.Section(gitDir: gitDir)
        let indexLock = gitDir + "index.lock"
        try Data().write(to: URL(fileURLWithPath: indexLock))
        section.record(lockPath: indexLock)
        XCTAssertEqual(try Data(contentsOf: journalURL), partial, "record leaves an undecodable journal alone")
        section.end()

        XCTAssertFalse(fm.fileExists(atPath: indexLock), "The section still removes its own lock")
        XCTAssertEqual(try Data(contentsOf: journalURL), partial, "end leaves an undecodable journal alone")
    }

    /// The install ID is kept out of backups, so a phone restored from another
    /// phone's backup gets its own ID.
    func testLockJournalInstallIDIsStableAndExcludedFromBackup() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180InstallID-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }

        let first = try XCTUnwrap(GitOwnLockJournal.loadInstallID(directory: dir))
        let second = GitOwnLockJournal.loadInstallID(directory: dir)
        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first, second)
        let file = dir.appendingPathComponent("gitsync-lock-install-id")
        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        XCTAssertNotEqual(GitOwnLockJournal.loadInstallID(directory: dir.appendingPathComponent("other")), first)
    }

    /// The state a fast-forward leaves right after the publish swap: the new
    /// index live at `index`, the old one at `index.lock`, recorded as a
    /// retained old index by an earlier run. Returns the old index's bytes.
    private func plantRetainedIndex(
        _ fixture: Fixture, session: String = "earlier-run"
    ) throws -> (gitDir: String, oldIndex: Data, newIndex: Data) {
        let fm = FileManager.default
        let gitDir = try gitDirPath(fixture)
        let index = gitDir + "index", lock = gitDir + "index.lock"
        let oldIndex = try Data(contentsOf: URL(fileURLWithPath: index))
        let newIndex = Data("published index\n".utf8)
        try newIndex.write(to: URL(fileURLWithPath: gitDir + "index.new"))
        try fm.moveItem(atPath: index, toPath: lock)
        try fm.moveItem(atPath: gitDir + "index.new", toPath: index)
        var entry = try journalEntry(forFileAt: lock, session: session,
                                     recordedPath: "index.lock", installID: GitOwnLockJournal.installID)
        entry.retainedIndex = GitOwnLockJournal.RetainedIndex(
            refName: "refs/heads/main", oldOID: fixture.baseSHA, newOID: fixture.remoteSHA,
            published: GitOwnLockJournal.FileIdentity(path: index)
        )
        try writeJournal([entry], gitDir: gitDir)
        return (gitDir, oldIndex, newIndex)
    }

    /// Killed after the index swap but before the branch moved: the old
    /// index is put back, never deleted, so index and HEAD agree again.
    func testRetainedOldIndexIsSwappedBackWhenBranchDidNotMove() async throws {
        let fixture = try await makeFastForwardFixture("Issue180RetainedBack")
        defer { fixture.cleanup() }
        let (gitDir, oldIndex, _) = try plantRetainedIndex(fixture)

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [gitDir + "index.lock"])

        XCTAssertFalse(FileManager.default.fileExists(atPath: gitDir + "index.lock"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: gitDir + "index")), oldIndex,
                       "The old index is live again")
        XCTAssertFalse(FileManager.default.fileExists(atPath: gitDir + GitOwnLockJournal.fileName))
        let execution = try await LocalGitService(localURL: fixture.repoURL)
            .executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertEqual(execution.pullResult?.newCommitSHA, fixture.remoteSHA)
        assertNoLockFiles(fixture)
    }

    /// Killed after the branch moved: the published index is right, and the
    /// retained old index is only garbage.
    func testRetainedOldIndexIsDeletedOnceBranchMoved() async throws {
        let fixture = try await makeFastForwardFixture("Issue180RetainedMoved")
        defer { fixture.cleanup() }
        let (gitDir, _, newIndex) = try plantRetainedIndex(fixture)
        try setLocalBranchRef(repoURL: fixture.repoURL, branch: "main", sha: fixture.remoteSHA)

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [gitDir + "index.lock"])

        XCTAssertFalse(FileManager.default.fileExists(atPath: gitDir + "index.lock"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: gitDir + "index")), newIndex)
    }

    /// The branch points somewhere neither run expected: the app can't tell
    /// which index is right, so the lock stays for the user.
    func testRetainedOldIndexIsLeftAloneWhenBranchMovedElsewhere() async throws {
        let fixture = try await makeFastForwardFixture("Issue180RetainedElsewhere")
        defer { fixture.cleanup() }
        let (gitDir, oldIndex, newIndex) = try plantRetainedIndex(fixture)
        var entries = try readJournal(gitDir: gitDir)
        entries[0].retainedIndex = GitOwnLockJournal.RetainedIndex(
            refName: "refs/heads/main", oldOID: String(repeating: "1", count: 40),
            newOID: String(repeating: "2", count: 40), published: entries[0].retainedIndex?.published
        )
        try writeJournal(entries, gitDir: gitDir)

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [])

        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: gitDir + "index.lock")), oldIndex)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: gitDir + "index")), newIndex)
        XCTAssertEqual(try readJournal(gitDir: gitDir), entries, "The entry is kept for a later attempt")
    }

    /// If swapping the old index back fails in-process, `release` keeps
    /// `index.lock`. Ending the section must not delete it; the next
    /// recovery puts it back once nothing holds the repository.
    func testSectionEndKeepsRetainedOldIndex() async throws {
        let fixture = try await makeFastForwardFixture("Issue180RetainedSection")
        defer { fixture.cleanup() }
        let (gitDir, oldIndex, _) = try plantRetainedIndex(fixture)
        let planted = try readJournal(gitDir: gitDir)[0]
        try writeJournal([], gitDir: gitDir)

        let section = GitOwnLockJournal.Section(gitDir: gitDir)
        section.record(lockPath: gitDir + "index.lock", retainedIndex: planted.retainedIndex)
        section.end()

        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: gitDir + "index.lock")), oldIndex,
                       "The old index is not deleted while the branch still names the old commit")
        XCTAssertEqual(try readJournal(gitDir: gitDir).count, 1)

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [gitDir + "index.lock"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: gitDir + "index")), oldIndex)
    }

    /// Section A's lock was released and section B (same process) took the
    /// same path. A ending must not drop B's entry.
    func testSectionEndRemovesOnlyItsOwnEntries() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180TwoSections-\(UUID().uuidString)/", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let gitDir = dir.path + "/"
        let headLock = gitDir + "HEAD.lock"

        let a = GitOwnLockJournal.Section(gitDir: gitDir)
        try Data("a\n".utf8).write(to: URL(fileURLWithPath: headLock))
        a.record(lockPath: headLock)
        try fm.removeItem(atPath: headLock)

        let b = GitOwnLockJournal.Section(gitDir: gitDir)
        try Data("b\n".utf8).write(to: URL(fileURLWithPath: headLock))
        b.record(lockPath: headLock)
        let bEntry = try XCTUnwrap(try readJournal(gitDir: gitDir).last)

        a.end()
        XCTAssertTrue(fm.fileExists(atPath: headLock), "B's lock is not A's to remove")
        XCTAssertEqual(try readJournal(gitDir: gitDir), [bEntry], "B's entry survives A ending")

        b.end()
        XCTAssertFalse(fm.fileExists(atPath: headLock))
        XCTAssertFalse(fm.fileExists(atPath: gitDir + GitOwnLockJournal.fileName))
    }

    /// A lock synced from a device with a fast clock is never reported as
    /// created in the future.
    func testHeldLockCreationDateIsNotInTheFuture() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180Future-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("HEAD.lock").path
        try Data().write(to: URL(fileURLWithPath: lock))
        let future = Date().addingTimeInterval(180)
        try fm.setAttributes([.creationDate: future, .modificationDate: future], ofItemAtPath: lock)

        let now = Date()
        guard case .lockFileUnavailable(_, let existedSince, _) = gitHeldLockError(path: lock, reason: "", now: now) else {
            return XCTFail("Unexpected error")
        }
        XCTAssertEqual(existedSince, now)
    }

    func testLockMessageShowsPathFromGitFolder() {
        let lock = "/private/var/mobile/Containers/Data/Application/0000/Documents/vault/.git/HEAD.lock"
        XCTAssertEqual(gitLockMessageForDisplay("failed to lock file '\(lock)' for writing", lockPath: lock),
                       "failed to lock file '.git/HEAD.lock' for writing")
    }

    /// An install-ID file that exists but can't be read (data protection
    /// before first unlock) is never replaced, or this install's journal
    /// entries would look like another device's from then on.
    func testUnreadableInstallIDFileIsNotReplaced() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180InstallIDLocked-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("gitsync-lock-install-id")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            try? fm.removeItem(at: dir)
        }
        try Data("original-id\n".utf8).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)

        let whileLocked = GitOwnLockJournal.loadInstallID(directory: dir)

        XCTAssertNil(whileLocked, "No throwaway ID: this launch journals nothing")
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original-id\n", "The file is left as it was")
        XCTAssertEqual(GitOwnLockJournal.loadInstallID(directory: dir), "original-id")
    }

    func testLockFailureReasonsAreLocalizedForCommonErrors() {
        for code in [EACCES, EPERM, EROFS, ENOSPC] {
            XCTAssertNotEqual(localizedLockFailureReason(errno: code), String(cString: strerror(code)), "errno \(code)")
        }
        XCTAssertEqual(localizedLockFailureReason(errno: EIO), String(cString: strerror(EIO)))
    }

    // MARK: Issue #180 review fixes

    /// The prepared index at `index.lock`, journaled the way
    /// `publishPreparedIndexRetainingLock` does before it swaps. Returns the
    /// old index's bytes.
    private func plantPreSwapIndexEntry(_ fixture: Fixture) throws -> (gitDir: String, oldIndex: Data) {
        let gitDir = try gitDirPath(fixture)
        let index = gitDir + "index", lock = gitDir + "index.lock"
        let oldIndex = try Data(contentsOf: URL(fileURLWithPath: index))
        try Data("published index\n".utf8).write(to: URL(fileURLWithPath: lock))
        var entry = try journalEntry(forFileAt: lock, session: "earlier-run",
                                     recordedPath: "index.lock", installID: GitOwnLockJournal.installID)
        entry.retainedIndex = GitOwnLockJournal.RetainedIndex(
            refName: "refs/heads/main", oldOID: fixture.baseSHA, newOID: fixture.remoteSHA,
            published: GitOwnLockJournal.FileIdentity(path: lock),
            retained: GitOwnLockJournal.FileIdentity(path: index)
        )
        try writeJournal([entry], gitDir: gitDir)
        return (gitDir, oldIndex)
    }

    /// Killed right after the publish swap, before the journal was rewritten:
    /// the old index at `index.lock` is not the file the entry was written
    /// for, but the entry still recognizes it, so it is swapped back instead
    /// of being reported as a foreign lock the user could delete.
    func testKillRightAfterIndexSwapPutsOldIndexBack() async throws {
        let fixture = try await makeFastForwardFixture("Issue180KillAfterSwap")
        defer { fixture.cleanup() }
        let (gitDir, oldIndex) = try plantPreSwapIndexEntry(fixture)
        let index = gitDir + "index", lock = gitDir + "index.lock"
        XCTAssertEqual(renamex_np(lock, index, UInt32(RENAME_SWAP)), 0)

        let status = await LocalGitService(localURL: fixture.repoURL).indexLockStatus()
        XCTAssertNil(status, "The app's own retained index is never offered for removal")

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [lock])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: index)), oldIndex, "The old index is live again")
        let execution = try await LocalGitService(localURL: fixture.repoURL)
            .executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertEqual(execution.pullResult?.newCommitSHA, fixture.remoteSHA)
        assertNoLockFiles(fixture)
    }

    /// Killed after journaling but before the swap: `index.lock` is still the
    /// prepared file, the live index never changed, and the lock is removed.
    func testKillBeforeIndexSwapRemovesPreparedIndex() async throws {
        let fixture = try await makeFastForwardFixture("Issue180KillBeforeSwap")
        defer { fixture.cleanup() }
        let (gitDir, oldIndex) = try plantPreSwapIndexEntry(fixture)

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [gitDir + "index.lock"])

        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: gitDir + "index")), oldIndex)
        assertNoLockFiles(fixture)
    }

    /// Commit, push, stage and discard journal their index lock too, so one a
    /// killed run left behind is cleared instead of blocking the next stage.
    func testStageClearsOwnIndexLockLeftByKilledRun() async throws {
        let fixture = try await makeFastForwardFixture("Issue180KilledStage")
        defer { fixture.cleanup() }
        let gitDir = try gitDirPath(fixture)
        let indexLock = gitDir + "index.lock"
        try Data("interrupted\n".utf8).write(to: URL(fileURLWithPath: indexLock))
        try writeJournal([try journalEntry(forFileAt: indexLock, session: "earlier-run",
                                           recordedPath: "index.lock", installID: GitOwnLockJournal.installID)],
                         gitDir: gitDir)
        try "changed\n".write(to: fixture.repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        try await LocalGitService(localURL: fixture.repoURL).stageAll()

        assertNoLockFiles(fixture)
    }

    /// An index lock with no journal entry is still never taken over.
    func testStageKeepsForeignIndexLock() async throws {
        let fixture = try await makeFastForwardFixture("Issue180ForeignStage")
        defer { fixture.cleanup() }
        let indexLock = try gitDirPath(fixture) + "index.lock"
        try Data().write(to: URL(fileURLWithPath: indexLock))
        try "changed\n".write(to: fixture.repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        do {
            try await LocalGitService(localURL: fixture.repoURL).stageAll()
            XCTFail("A foreign index.lock must stop staging")
        } catch LocalGitError.indexLocked {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexLock))
    }

    /// Entries another install left (a throwaway install ID, a restored
    /// backup) are pruned once their lock file has been gone for a day; a
    /// recent one may belong to a lock iCloud has not synced yet.
    func testForeignJournalEntryIsPrunedOnceItsLockIsLongGone() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180Prune-\(UUID().uuidString)/", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let gitDir = dir.path + "/"
        let now = Date()
        func entry(_ relative: String, keepFile: Bool, age: TimeInterval) throws -> GitOwnLockJournal.Entry {
            let path = gitDir + relative
            try Data().write(to: URL(fileURLWithPath: path))
            var entry = try journalEntry(forFileAt: path, session: "other", recordedPath: relative, installID: "other-install")
            entry.recordedAt = now.timeIntervalSince1970 - age
            if !keepFile { try fm.removeItem(atPath: path) }
            return entry
        }
        let day = GitOwnLockJournal.foreignEntryRetention
        let longGone = try entry("HEAD.lock", keepFile: false, age: day + 60)
        let recentlyGone = try entry("index.lock", keepFile: false, age: 60)
        let oldButHeld = try entry("ORIG_HEAD.lock", keepFile: true, age: day + 60)
        try writeJournal([longGone, recentlyGone, oldButHeld], gitDir: gitDir)

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir, now: now), [])

        XCTAssertEqual(try readJournal(gitDir: gitDir), [recentlyGone, oldButHeld])
        XCTAssertTrue(fm.fileExists(atPath: gitDir + "ORIG_HEAD.lock"), "Another device's lock is never removed")
    }

    /// A `record` whose journal write was skipped (the journal could not be
    /// decoded at that moment) leaves an older entry of this run for the same
    /// path. Ending the section removes it too.
    func testSectionEndDropsOwnEntryLeftByFailedJournalWrite() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180FailedWrite-\(UUID().uuidString)/", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let gitDir = dir.path + "/"
        let headLock = gitDir + "HEAD.lock"
        let journalURL = URL(fileURLWithPath: gitDir + GitOwnLockJournal.fileName)

        let section = GitOwnLockJournal.Section(gitDir: gitDir)
        try Data("first\n".utf8).write(to: URL(fileURLWithPath: headLock))
        let older = try journalEntry(forFileAt: headLock, session: GitOwnLockJournal.sessionID,
                                     recordedPath: "HEAD.lock", installID: GitOwnLockJournal.installID)
        try fm.removeItem(atPath: headLock)
        try Data("second\n".utf8).write(to: URL(fileURLWithPath: headLock))
        try Data("not json".utf8).write(to: journalURL)
        section.record(lockPath: headLock)
        try writeJournal([older], gitDir: gitDir)
        try fm.removeItem(atPath: headLock)

        section.end()

        XCTAssertFalse(fm.fileExists(atPath: journalURL.path), "No entry of the finished section is left behind")
    }

    /// While the branch lock is busy, HEAD.lock is not held across the wait,
    /// so other Git clients can still update HEAD.
    func testRefLockWaitDoesNotHoldHEADLock() async throws {
        let fixture = try await makeFastForwardFixture("Issue180WaitReleasesHEAD")
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let gitDir = try gitDirPath(fixture)
        let headLock = gitDir + "HEAD.lock", branchLock = gitDir + "refs/heads/main.lock"
        try Data().write(to: URL(fileURLWithPath: branchLock))
        let repoPath = fixture.repoURL.path

        let locking = Task.detached { () -> Bool in
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            guard git_repository_open(&repo, repoPath) == 0 else { return false }
            var transaction: OpaquePointer?
            defer { if let transaction { git_transaction_free(transaction) } }
            do {
                try await lockRefsInNewTransactionForTesting(
                    &transaction, repo: repo, refNames: ["HEAD", "refs/heads/main"],
                    deadline: ProcessInfo.processInfo.systemUptime + 5
                )
                return true
            } catch {
                return false
            }
        }
        try await Task.sleep(for: .milliseconds(150))
        var held = 0
        for _ in 0..<20 {
            if fm.fileExists(atPath: headLock) { held += 1 }
            try await Task.sleep(for: .milliseconds(15))
        }
        try fm.removeItem(atPath: branchLock)
        let locked = await locking.value

        XCTAssertTrue(locked, "The refs are locked once the branch lock is released")
        XCTAssertLessThanOrEqual(held, 2, "HEAD.lock was held during \(held) of 20 samples while waiting")
        XCTAssertFalse(fm.fileExists(atPath: headLock), "Freeing the transaction releases its locks")
    }

    /// A ref lock still held when the wait runs out reports a localized
    /// reason, not libgit2's English text repeating the path.
    /// A pull that waits for another client's index.lock holds no ref lock
    /// meanwhile, so that client's commit can still take HEAD.lock.
    func testFastForwardIndexLockWaitHoldsNoRefLock() async throws {
        let fixture = try await makeFastForwardFixture("Issue180IndexWaitNoRefLocks")
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let gitDir = try gitDirPath(fixture)
        let indexLock = gitDir + "index.lock"
        let headLock = gitDir + "HEAD.lock", branchLock = gitDir + "refs/heads/main.lock"
        try Data().write(to: URL(fileURLWithPath: indexLock))
        let repoURL = fixture.repoURL

        let pulling = Task.detached {
            try await LocalGitService(localURL: repoURL).executePullOnly(pat: "", expectedBranch: "main")
        }
        // The fetch runs before the lock wait; sample until the pull is done
        // or the index lock has been held for a while.
        var refLockSeen = 0
        for _ in 0..<40 {
            if fm.fileExists(atPath: headLock) || fm.fileExists(atPath: branchLock) { refLockSeen += 1 }
            try await Task.sleep(for: .milliseconds(25))
        }
        try fm.removeItem(atPath: indexLock)
        let execution = try await pulling.value

        XCTAssertEqual(refLockSeen, 0, "A ref lock was held in \(refLockSeen) of 40 samples while index.lock was busy")
        XCTAssertEqual(execution.pullResult?.newCommitSHA, fixture.remoteSHA)
        assertNoLockFiles(fixture)
    }

    /// A journal that still can't be decoded after the grace period is moved
    /// aside, so automatic recovery doesn't stay off in that vault for good.
    /// The read-only status query never moves it.
    func testUndecodableJournalIsMovedAsideAfterGracePeriod() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180OldBadJournal-\(UUID().uuidString)/", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let gitDir = dir.path + "/"
        let journalPath = gitDir + GitOwnLockJournal.fileName
        try Data(#"[{"session":"other","pid":1,"path":"HEAD.lo"#.utf8).write(to: URL(fileURLWithPath: journalPath))
        let old = Date().addingTimeInterval(-(GitOwnLockJournal.corruptJournalGracePeriod + 60))
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: journalPath)

        XCTAssertEqual(GitOwnLockJournal.staleOwnLockPaths(gitDir: gitDir), [])
        XCTAssertTrue(fm.fileExists(atPath: journalPath), "The status query leaves the journal alone")

        XCTAssertEqual(GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir), [])
        XCTAssertFalse(fm.fileExists(atPath: journalPath))
        XCTAssertTrue(fm.fileExists(atPath: journalPath + ".corrupt"))

        let section = GitOwnLockJournal.Section(gitDir: gitDir)
        let indexLock = gitDir + "index.lock"
        try Data().write(to: URL(fileURLWithPath: indexLock))
        section.record(lockPath: indexLock)
        XCTAssertEqual(try readJournal(gitDir: gitDir).map(\.path), ["index.lock"], "Journaling works again")
        section.end()
    }

    /// Waiting on a busy branch lock must not journal the HEAD lock each
    /// attempt takes and releases: only a fully locked transaction is
    /// recorded, so the journal isn't rewritten every 100 ms of the wait.
    func testRefLocksAreJournaledOnlyOnceTheTransactionIsLocked() async throws {
        let fixture = try await makeFastForwardFixture("Issue180JournalOnce")
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let gitDir = try gitDirPath(fixture)
        let journalPath = gitDir + GitOwnLockJournal.fileName
        let branchLock = gitDir + "refs/heads/main.lock"
        try Data("foreign\n".utf8).write(to: URL(fileURLWithPath: branchLock))
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        XCTAssertEqual(git_repository_open(&repo, fixture.repoURL.path), 0)

        let section = GitOwnLockJournal.Section(gitDir: gitDir, recover: false)
        var busy: OpaquePointer?
        do {
            try await lockRefsInNewTransactionForTesting(
                &busy, repo: repo, refNames: ["HEAD", "refs/heads/main"], journal: section,
                deadline: ProcessInfo.processInfo.systemUptime + 0.3
            )
            XCTFail("The branch lock is held, so the transaction must not lock")
        } catch {}
        if let busy { git_transaction_free(busy) }
        XCTAssertFalse(fm.fileExists(atPath: journalPath), "No attempt locked every ref, so nothing is journaled")

        try fm.removeItem(atPath: branchLock)
        var locked: OpaquePointer?
        try await lockRefsInNewTransactionForTesting(
            &locked, repo: repo, refNames: ["HEAD", "refs/heads/main"], journal: section,
            deadline: ProcessInfo.processInfo.systemUptime + 1
        )
        XCTAssertEqual(try readJournal(gitDir: gitDir).map(\.path).sorted(), ["HEAD.lock", "refs/heads/main.lock"])
        if let locked { git_transaction_free(locked) }
        section.end()
        XCTAssertFalse(fm.fileExists(atPath: journalPath))
    }

    /// A lock path spelled through a symlinked vault path is recorded
    /// relative to the Git directory, so recovery and `record` key it alike.
    func testSectionRecordsLockPathGivenThroughSymlinkRelatively() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180AliasRecord-\(UUID().uuidString)", isDirectory: true)
        let alias = fm.temporaryDirectory.appendingPathComponent("SyncMD-Issue180AliasRecordLink-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: dir)
        defer {
            try? fm.removeItem(at: alias)
            try? fm.removeItem(at: dir)
        }
        let section = GitOwnLockJournal.Section(gitDir: dir.path, recover: false)
        let aliasLock = alias.path + "/index.lock"
        try Data().write(to: URL(fileURLWithPath: aliasLock))
        section.record(lockPath: aliasLock)
        XCTAssertEqual(try readJournal(gitDir: dir.path + "/").map(\.path), ["index.lock"])
        section.end()
        XCTAssertFalse(fm.fileExists(atPath: aliasLock))
    }

    /// The Git tab clears this app's own stale locks when the repository is
    /// idle, instead of hiding them until the next sync while they block
    /// other Git apps. While an operation holds the repository it waits for
    /// nothing and leaves them to that operation's lease.
    func testIdleRecoveryClearsOwnStaleLocksOnlyWhenRepositoryIsFree() async throws {
        let fixture = try await makeFastForwardFixture("Issue180IdleRecovery")
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let gitDir = try gitDirPath(fixture)
        let headLock = gitDir + "HEAD.lock"
        try Data("interrupted\n".utf8).write(to: URL(fileURLWithPath: headLock))
        try writeJournal([try journalEntry(forFileAt: headLock, session: "earlier-run", recordedPath: "HEAD.lock")],
                         gitDir: gitDir)
        let service = LocalGitService(localURL: fixture.repoURL)
        let hasStale = await service.hasOwnStaleLocks()
        XCTAssertTrue(hasStale)

        let coordinator = RepositoryOperationCoordinator()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let url = fixture.repoURL
        let holder = Task {
            try await coordinator.withRepository(at: url) {
                startedContinuation.yield()
                for await _ in release { break }
            }
        }
        for await _ in started { break }
        // The lease grant recovered once; plant the stale lock again so the
        // busy path has something it must leave alone.
        try Data("interrupted\n".utf8).write(to: URL(fileURLWithPath: headLock))
        try writeJournal([try journalEntry(forFileAt: headLock, session: "earlier-run", recordedPath: "HEAD.lock")],
                         gitDir: gitDir)
        let whileBusy = await coordinator.recoverOwnStaleLocksIfIdle(at: url)
        XCTAssertFalse(whileBusy)
        XCTAssertTrue(fm.fileExists(atPath: headLock))
        releaseContinuation.yield()
        try await holder.value

        let whenIdle = await coordinator.recoverOwnStaleLocksIfIdle(at: url)
        XCTAssertTrue(whenIdle)
        XCTAssertFalse(fm.fileExists(atPath: headLock))
        let stillStale = await service.hasOwnStaleLocks()
        XCTAssertFalse(stillStale)
        // The repository is free again afterwards.
        try await coordinator.withRepository(at: url) {}
    }

    func testHeldRefLockReasonIsLocalized() async throws {
        let fixture = try await makeFastForwardFixture("Issue180HeldReason")
        defer { fixture.cleanup() }
        let headLock = try gitDirPath(fixture) + "HEAD.lock"
        try Data().write(to: URL(fileURLWithPath: headLock))
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        XCTAssertEqual(git_repository_open(&repo, fixture.repoURL.path), 0)
        var transaction: OpaquePointer?
        defer { if let transaction { git_transaction_free(transaction) } }

        do {
            try await lockRefsInNewTransactionForTesting(&transaction, repo: repo, refNames: ["HEAD"],
                                                         deadline: ProcessInfo.processInfo.systemUptime)
            XCTFail("A foreign HEAD.lock must not be taken")
        } catch LocalGitError.lockFileUnavailable(let path, _, let reason) {
            XCTAssertEqual(path, headLock)
            XCTAssertEqual(reason, String(localized: "The lock was released while waiting. Try again."))
            let message = LocalGitError.lockFileUnavailable(path: path, existedSince: nil, reason: reason)
                .localizedDescription
            XCTAssertEqual(message.components(separatedBy: "HEAD.lock").count, 2, "The path appears once: \(message)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: headLock))
    }
}

/// Issue #180: when iOS's background time runs out mid-sync, the cancelled
/// Git operation gets the time that is left to unwind and release its lock
/// files, instead of the app being suspended while it still holds them.
@MainActor
final class Issue180BackgroundExpiryTests: XCTestCase {
    func testGraceLeavesASafetyMarginAndIsCapped() {
        XCTAssertEqual(SyncBackgroundExpiry.grace(backgroundTimeRemaining: 3), 2)
        XCTAssertEqual(SyncBackgroundExpiry.grace(backgroundTimeRemaining: 30), SyncBackgroundExpiry.maximumGrace)
        // In the foreground iOS reports .greatestFiniteMagnitude.
        XCTAssertEqual(SyncBackgroundExpiry.grace(backgroundTimeRemaining: .greatestFiniteMagnitude),
                       SyncBackgroundExpiry.maximumGrace)
        XCTAssertEqual(SyncBackgroundExpiry.grace(backgroundTimeRemaining: 1), 0)
        XCTAssertEqual(SyncBackgroundExpiry.grace(backgroundTimeRemaining: 0.4), 0)
        XCTAssertEqual(SyncBackgroundExpiry.grace(backgroundTimeRemaining: -2), 0)
        XCTAssertEqual(SyncBackgroundExpiry.grace(backgroundTimeRemaining: .nan), 0)
    }

    func testExpiryCancelsFirstAndEndsOnlyAfterTheGrace() {
        var events: [String] = []
        var scheduled: (delay: TimeInterval, work: @MainActor () -> Void)?
        SyncBackgroundExpiry.handle(
            backgroundTimeRemaining: 4,
            cancel: { events.append("cancel") },
            end: { events.append("end") },
            schedule: { delay, work in
                events.append("schedule")
                scheduled = (delay, work)
            }
        )
        // Cancelled at once, but the background time is still held.
        XCTAssertEqual(events, ["cancel", "schedule"])
        XCTAssertEqual(scheduled?.delay, 3)
        scheduled?.work()
        XCTAssertEqual(events, ["cancel", "schedule", "end"])
    }

    func testExpiryWithNoTimeLeftEndsAtOnce() {
        var events: [String] = []
        SyncBackgroundExpiry.handle(
            backgroundTimeRemaining: 0.5,
            cancel: { events.append("cancel") },
            end: { events.append("end") },
            schedule: { _, _ in XCTFail("nothing to wait for") }
        )
        XCTAssertEqual(events, ["cancel", "end"])
    }
}

// MARK: - Issue #353: resumable, streamed Git LFS downloads

/// Hands a body out in two parts and is cancelled between them, the way a
/// background task that runs out of time stops a download part-way.
private final class InterruptedLFSDownloadTransport: GitLFSHTTPTransport, @unchecked Sendable {
    let batchResponse: Data
    let body: Data
    let deliveredBeforeCancel: Int

    init(batchResponse: Data, body: Data, deliveredBeforeCancel: Int) {
        self.batchResponse = batchResponse
        self.body = body
        self.deliveredBeforeCancel = deliveredBeforeCancel
    }

    func response(for request: URLRequest, body: Data?) async throws -> (Data, HTTPURLResponse) {
        (batchResponse, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    func streamResponse(
        for request: URLRequest,
        onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void,
        onChunk: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        try onResponse(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        try onChunk(body.prefix(deliveredBeforeCancel))
        throw CancellationError()
    }
}

/// Serves LFS downloads through a real URLSession, in small chunks and with
/// Range support, so the streaming delegate path is exercised end to end.
private final class ChunkedLFSURLProtocol: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var rangeHeaders: [String?] = []

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "lfs-stream.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let body = Self.body
        let range = request.value(forHTTPHeaderField: "Range")
        Self.rangeHeaders.append(range)
        Self.lock.unlock()

        var start = 0
        var status = 200
        var headers: [String: String] = [:]
        if let range, range.hasPrefix("bytes="), let offset = Int(range.dropFirst(6).dropLast()) {
            start = offset
            status = 206
            headers["Content-Range"] = "bytes \(offset)-\(body.count - 1)/\(body.count)"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var index = start
        while index < body.count {
            let end = min(body.count, index + 7)
            client?.urlProtocol(self, didLoad: body.subdata(in: index..<end))
            index = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class LockedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [GitTransferEvent] = []
    func append(_ event: GitTransferEvent) { lock.lock(); storage.append(event); lock.unlock() }
    var all: [GitTransferEvent] { lock.lock(); defer { lock.unlock() }; return storage }
}

final class GitLFSResumableDownloadTests: XCTestCase {
    private struct Fixture {
        let repoURL: URL
        let fileURL: URL
        let content: Data
        let pointer: GitLFSPointer
        var partialURL: URL { repoURL.appendingPathComponent(".git/lfs/incomplete/\(pointer.oid)") }
        var objectURL: URL {
            repoURL.appendingPathComponent(".git/lfs/objects/\(pointer.oid.prefix(2))/\(pointer.oid.dropFirst(2).prefix(2))/\(pointer.oid)")
        }
        var downloadHref: String { "https://lfs.example.test/objects/\(pointer.oid)" }
        var batchResponse: Data {
            Data("""
            {"transfer":"basic","objects":[{"oid":"\(pointer.oid)","size":\(pointer.size),"actions":{"download":{"href":"\(downloadHref)"}}}]}
            """.utf8)
        }
    }

    private func makeFixture(_ content: Data = Data((0..<4096).map { UInt8($0 % 251) })) throws -> Fixture {
        let fm = FileManager.default
        let repoURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSResume-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: repoURL.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try """
        [remote "origin"]
            url = https://github.com/example/vault.git
        """.write(to: repoURL.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        let pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: content), size: Int64(content.count))
        let fileURL = repoURL.appendingPathComponent("Big.pdf")
        try Data(pointer.serializedString.utf8).write(to: fileURL)
        return Fixture(repoURL: repoURL, fileURL: fileURL, content: content, pointer: pointer)
    }

    private func isBatch(_ request: URLRequest) -> Bool {
        request.url?.absoluteString == "https://github.com/example/vault.git/info/lfs/objects/batch"
    }

    func testDownloadResumesFromPartialFileWithRangeRequest() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.repoURL) }
        let kept = 1000
        try FileManager.default.createDirectory(at: fixture.partialURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fixture.content.prefix(kept).write(to: fixture.partialURL)
        var seenRange: String?

        let transport = MockGitLFSTransport(headersHandler: { request, _ in
            if self.isBatch(request) { return (fixture.batchResponse, 200, [:]) }
            XCTAssertEqual(request.url?.absoluteString, fixture.downloadHref)
            seenRange = request.value(forHTTPHeaderField: "Range")
            let total = fixture.content.count
            return (fixture.content.suffix(from: kept), 206, ["Content-Range": "bytes \(kept)-\(total - 1)/\(total)"])
        })

        let result = try await GitLFSService(localURL: fixture.repoURL, credentials: .gitHubPAT("ghp_test"), transport: transport)
            .hydrateWorktree()

        XCTAssertEqual(seenRange, "bytes=\(kept)-")
        XCTAssertEqual(result.checkedOutCount, 1)
        XCTAssertEqual(try Data(contentsOf: fixture.fileURL), fixture.content)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.partialURL.path), "the partial file moves into the object store")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.objectURL.path))
    }

    func testDownloadStartsOverWhenServerIgnoresRange() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.repoURL) }
        try FileManager.default.createDirectory(at: fixture.partialURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fixture.content.prefix(700).write(to: fixture.partialURL)

        let transport = MockGitLFSTransport(headersHandler: { request, _ in
            if self.isBatch(request) { return (fixture.batchResponse, 200, [:]) }
            return (fixture.content, 200, [:])
        })

        _ = try await GitLFSService(localURL: fixture.repoURL, credentials: .gitHubPAT("ghp_test"), transport: transport)
            .hydrateWorktree()

        XCTAssertEqual(try Data(contentsOf: fixture.fileURL), fixture.content)
    }

    func testCancelledDownloadKeepsReceivedBytesAndNextRunFinishesFromThere() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.repoURL) }
        let firstPart = 1500
        let interrupted = InterruptedLFSDownloadTransport(
            batchResponse: fixture.batchResponse, body: fixture.content, deliveredBeforeCancel: firstPart
        )

        do {
            _ = try await GitLFSService(localURL: fixture.repoURL, credentials: .gitHubPAT("ghp_test"), transport: interrupted)
                .hydrateWorktree()
            XCTFail("the interrupted download should report cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "got \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: fixture.partialURL), fixture.content.prefix(firstPart))
        XCTAssertEqual(try Data(contentsOf: fixture.fileURL), Data(fixture.pointer.serializedString.utf8), "the pointer stays until the object is complete")

        var resumedFrom: String?
        let resuming = MockGitLFSTransport(headersHandler: { request, _ in
            if self.isBatch(request) { return (fixture.batchResponse, 200, [:]) }
            resumedFrom = request.value(forHTTPHeaderField: "Range")
            let total = fixture.content.count
            return (fixture.content.suffix(from: firstPart), 206, ["Content-Range": "bytes \(firstPart)-\(total - 1)/\(total)"])
        })
        _ = try await GitLFSService(localURL: fixture.repoURL, credentials: .gitHubPAT("ghp_test"), transport: resuming)
            .hydrateWorktree()

        XCTAssertEqual(resumedFrom, "bytes=\(firstPart)-")
        XCTAssertEqual(try Data(contentsOf: fixture.fileURL), fixture.content)
    }

    func testCorruptDownloadIsDiscardedAndPointerKept() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.repoURL) }
        var wrong = fixture.content
        wrong[10] ^= 0xFF

        let transport = MockGitLFSTransport(headersHandler: { request, _ in
            if self.isBatch(request) { return (fixture.batchResponse, 200, [:]) }
            return (wrong, 200, [:])
        })

        do {
            _ = try await GitLFSService(localURL: fixture.repoURL, credentials: .gitHubPAT("ghp_test"), transport: transport)
                .hydrateWorktree()
            XCTFail("a corrupt object must not be checked out")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("verification"), "got \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.partialURL.path), "bad bytes must not be resumed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.objectURL.path))
        XCTAssertEqual(try Data(contentsOf: fixture.fileURL), Data(fixture.pointer.serializedString.utf8))
    }

    func testOversizedBodyIsRejected() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.repoURL) }
        let transport = MockGitLFSTransport(headersHandler: { request, _ in
            if self.isBatch(request) { return (fixture.batchResponse, 200, [:]) }
            return (fixture.content + Data([1, 2, 3]), 200, [:])
        })

        do {
            _ = try await GitLFSService(localURL: fixture.repoURL, credentials: .gitHubPAT("ghp_test"), transport: transport)
                .hydrateWorktree()
            XCTFail("more bytes than the pointer's size must fail")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: fixture.fileURL), Data(fixture.pointer.serializedString.utf8))
    }

    func testExpiredDownloadLinkIsRefreshedOnce() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.repoURL) }
        var batches = 0
        var downloads = 0
        let transport = MockGitLFSTransport(headersHandler: { request, _ in
            if self.isBatch(request) { batches += 1; return (fixture.batchResponse, 200, [:]) }
            downloads += 1
            return downloads == 1 ? (Data("expired".utf8), 403, [:]) : (fixture.content, 200, [:])
        })

        _ = try await GitLFSService(localURL: fixture.repoURL, credentials: .gitHubPAT("ghp_test"), transport: transport)
            .hydrateWorktree()

        XCTAssertEqual(batches, 2)
        XCTAssertEqual(downloads, 2)
        XCTAssertEqual(try Data(contentsOf: fixture.fileURL), fixture.content)
    }

    func testURLSessionStreamsChunksAndResumesWithRange() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.repoURL) }
        let kept = 2048
        try FileManager.default.createDirectory(at: fixture.partialURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fixture.content.prefix(kept).write(to: fixture.partialURL)
        ChunkedLFSURLProtocol.lock.lock()
        ChunkedLFSURLProtocol.body = fixture.content
        ChunkedLFSURLProtocol.rangeHeaders = []
        ChunkedLFSURLProtocol.lock.unlock()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChunkedLFSURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let chunks = LockedEvents()
        var request = URLRequest(url: URL(string: "https://lfs-stream.example.test/object")!)
        request.setValue("bytes=\(kept)-", forHTTPHeaderField: "Range")
        var received = Data()
        let lock = NSLock()
        try await session.streamResponse(
            for: request,
            onResponse: { response in XCTAssertEqual(response.statusCode, 206) },
            onChunk: { chunk in
                lock.lock(); received.append(chunk); lock.unlock()
                chunks.append(.lfsDownloadFinished)
            }
        )

        XCTAssertEqual(received, fixture.content.suffix(from: kept))
        XCTAssertFalse(chunks.all.isEmpty)
        XCTAssertEqual(ChunkedLFSURLProtocol.rangeHeaders, ["bytes=\(kept)-"])
    }

    func testDownloadReportsProgressToRepositoryObserver() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.repoURL) }
        let events = LockedEvents()
        GitTransferProgressCenter.shared.observe(path: fixture.repoURL.path) { events.append($0) }
        defer { GitTransferProgressCenter.shared.stopObserving(path: fixture.repoURL.path) }
        let transport = MockGitLFSTransport(headersHandler: { request, _ in
            if self.isBatch(request) { return (fixture.batchResponse, 200, [:]) }
            return (fixture.content, 200, [:])
        })

        _ = try await GitLFSService(localURL: fixture.repoURL, credentials: .gitHubPAT("ghp_test"), transport: transport)
            .hydrateWorktree()

        let size = fixture.pointer.size
        XCTAssertEqual(events.all.first, .lfsDownloadProgress(completedObjects: 0, totalObjects: 1, completedBytes: 0, totalBytes: size))
        XCTAssertTrue(events.all.contains(.lfsDownloadProgress(completedObjects: 1, totalObjects: 1, completedBytes: size, totalBytes: size)))
        XCTAssertEqual(events.all.last, .lfsDownloadFinished)
    }

    func testSyncActivityShowsLFSDownloadStep() {
        var activity = SyncActivity(repoID: UUID(), kind: .pull, vaultName: "Vault", branch: "main", host: "github.com", commitsAhead: 0)
        activity.apply(.lfsDownloadProgress(completedObjects: 1, totalObjects: 4, completedBytes: 500, totalBytes: 1000))

        let step = activity.steps.first { $0.kind == .lfsDownload }
        XCTAssertEqual(step?.status, .active)
        XCTAssertEqual(step?.fraction, 0.5)
        XCTAssertEqual(activity.steps.filter { $0.status == .active }.count, 1, "earlier steps are finished once LFS downloads start")

        activity.apply(.lfsDownloadFinished)
        XCTAssertEqual(activity.steps.first { $0.kind == .lfsDownload }?.status, .done)
    }

    func testPendingHydrationRecordMergesAndClears() throws {
        let repoURL = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMD-LFSPending-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repoURL) }

        XCTAssertNil(GitLFSPendingHydration.load(from: repoURL))
        XCTAssertEqual(GitLFSPendingHydration.merge([], into: repoURL).paths, [])
        XCTAssertNil(GitLFSPendingHydration.load(from: repoURL), "an empty set writes no record")

        let first = GitLFSPendingHydration.merge(["a.pdf"], into: repoURL)
        let second = GitLFSPendingHydration.merge(["b.pdf"], into: repoURL)
        XCTAssertEqual(first.paths, ["a.pdf"])
        XCTAssertEqual(second.paths, ["a.pdf", "b.pdf"])

        GitLFSPendingHydration.clear(first, in: repoURL)
        XCTAssertEqual(GitLFSPendingHydration.load(from: repoURL)?.paths, ["b.pdf"], "paths added meanwhile stay pending")
        GitLFSPendingHydration.clear(second, in: repoURL)
        XCTAssertNil(GitLFSPendingHydration.load(from: repoURL))

        let everything = GitLFSPendingHydration.merge(nil, into: repoURL)
        XCTAssertNil(everything.paths)
        XCTAssertNil(GitLFSPendingHydration.merge(["c.pdf"], into: repoURL).paths, "a whole-tree record absorbs paths")
        GitLFSPendingHydration.clear(everything, in: repoURL)
        XCTAssertNil(GitLFSPendingHydration.load(from: repoURL))
    }

    func testCancellationIsRecognisedByType() {
        XCTAssertTrue(CancellationError().isCancellation)
        XCTAssertTrue(URLError(.cancelled).isCancellation)
        XCTAssertTrue(CocoaError(.userCancelled).isCancellation)
        XCTAssertTrue(NSError(domain: "wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: CancellationError()]).isCancellation)
        XCTAssertFalse(URLError(.timedOut).isCancellation)
        XCTAssertFalse(LocalGitError.lfsFailed("Swift.CancellationError").isCancellation, "message text is not a cancellation")
    }

    /// The reporter's loop: a pull moved HEAD, LFS hydration was interrupted,
    /// and every later run saw "up to date" and never fetched the files.
    func testUpToDatePullFinishesLFSHydrationAnInterruptedPullLeftBehind() async throws {
        let fm = FileManager.default
        let repoURL = try makeTemporaryGitRepository(prefix: "SyncMD-LFSResumeAfterPull")
        defer { try? fm.removeItem(at: repoURL) }
        let originURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-LFSResumeAfterPull-Origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: originURL) }
        let fileURL = repoURL.appendingPathComponent("Manual.pdf")
        let oldData = Data("old hydrated data\n".utf8)
        let newData = Data("new hydrated data after a long download\n".utf8)
        try "*.pdf filter=lfs diff=lfs merge=lfs -text\n".write(
            to: repoURL.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8
        )
        try oldData.write(to: fileURL)
        let setup = LocalGitService(localURL: repoURL)
        try await setup.stageAll()
        let baseSHA = try await setup.commitLocal(message: "Base LFS", authorName: "Tests", authorEmail: "tests@example.com")
        try newData.write(to: fileURL)
        try await setup.stageAll()
        let remoteSHA = try await setup.commitLocal(message: "Remote LFS", authorName: "Tests", authorEmail: "tests@example.com")
        try makeBareOrigin(at: originURL, copyingObjectsFrom: repoURL, headSHA: remoteSHA)
        try setLocalAndRemoteTrackingRefs(repoURL: repoURL, localSHA: baseSHA, remoteSHA: remoteSHA)
        try checkoutHeadTree(repoURL: repoURL)
        try oldData.write(to: fileURL)
        try await setup.setRemoteURL(name: "origin", url: "file://localhost\(originURL.path)")

        // The new object is not on the device yet, so hydration cannot finish
        // (as when background time runs out mid-download).
        let newOID = GitLFSPointer.sha256Hex(for: newData)
        let objectURL = repoURL.appendingPathComponent(".git/lfs/objects/\(newOID.prefix(2))/\(newOID.dropFirst(2).prefix(2))/\(newOID)")
        let parkedURL = fm.temporaryDirectory.appendingPathComponent("SyncMD-parked-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: parkedURL) }
        try fm.moveItem(at: objectURL, to: parkedURL)

        let first = try await setup.executePullOnly(pat: "", expectedBranch: "main")
        XCTAssertEqual(first.plan.action, .fastForward)
        XCTAssertNotNil(first.pullResult?.attention, "HEAD moved but the LFS file is still a pointer")
        XCTAssertNotEqual(try Data(contentsOf: fileURL), newData)
        XCTAssertNotNil(GitLFSPendingHydration.load(from: repoURL), "the unfinished hydration is remembered")

        // The object arrives (a later run's download finished).
        try fm.moveItem(at: parkedURL, to: objectURL)

        let result = await RepositoryPullRunner().run(repository: setup, credentials: "", expectedBranch: "main")

        XCTAssertEqual(result, .updated(branch: "main", commitSHA: remoteSHA))
        XCTAssertEqual(try Data(contentsOf: fileURL), newData)
        XCTAssertNil(GitLFSPendingHydration.load(from: repoURL))
        let info = try await setup.repoInfo()
        XCTAssertEqual(info.commitSHA, remoteSHA)
    }
}


final class NewFileTemplateTests: XCTestCase {
    func testFillsPlaceholdersWithPOSIXLocale() {
        var c = DateComponents(); c.year = 2026; c.month = 3; c.day = 7; c.hour = 9; c.minute = 5
        let now = Calendar(identifier: .gregorian).date(from: c)!
        let out = NewFileSheet.fillTemplate("# {{title}}\n{{date}} {{time}} {{title}}", title: "standup", now: now)
        XCTAssertEqual(out, "# standup\n2026-03-07 09:05 standup")
    }

    func testLoadsOnlyEligibleTemplatesSortedByName() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tpl-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Templates")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try "b".write(to: folder.appendingPathComponent("Zed.md"), atomically: true, encoding: .utf8)
        try "a".write(to: folder.appendingPathComponent("alpha.MD"), atomically: true, encoding: .utf8)
        try "x".write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try String(repeating: "x", count: NewFileSheet.maxTemplateBytes + 1)
            .write(to: folder.appendingPathComponent("big.md"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("link.md"), withDestinationURL: folder.appendingPathComponent("Zed.md"))
        try fm.createDirectory(at: folder.appendingPathComponent("dir.md"), withIntermediateDirectories: false)
        let found = NewFileSheet.readTemplates(vaultRoot: root)
        XCTAssertEqual(found.map(\.name), ["alpha", "Zed"])
        XCTAssertEqual(found.map(\.content), ["a", "b"])
        XCTAssertEqual(NewFileSheet.readTemplates(vaultRoot: folder), [])
    }
}

@MainActor
final class DebugLogRedactionTests: XCTestCase {
    private let secrets = [
        "ghp_abcdefghijklmnopqrstuvwxyz0123456789",
        "github_pat_11ABCDEFG0abcdefghijklmnop_qrstuvwxyz",
        "gho_abcdefghijklmnopqrstuvwxyz0123456789",
        "glpat-abcdefghij0123456789",
        "hunter2secret",
        "s3cr3tT0kenValue",
    ]

    func testRedactRemovesCredentials() {
        let inputs = [
            "push failed for https://x-access-token:\(secrets[0])@github.com/o/r.git",
            "using \(secrets[1]) and \(secrets[2]) and \(secrets[3])",
            "clone https://alice:\(secrets[4])@example.com/r.git failed",
            "Authorization: Bearer \(secrets[5])",
            "request failed access_token=\(secrets[5])&x=1",
            "{\"password\": \"\(secrets[4])\"}",
        ]
        for input in inputs {
            let output = DebugLogger.redact(input)
            for secret in secrets {
                XCTAssertFalse(output.contains(secret), "\(secret) leaked in: \(output)")
            }
            XCTAssertTrue(output.contains(DebugLogger.redactionMarker), output)
        }
    }

    func testRedactLeavesOrdinaryTextAlone() {
        let text = "Pull failed: could not resolve host github.com (origin/main)"
        XCTAssertEqual(DebugLogger.redact(text), text)
    }

    func testLoggedAndExportedTextNeverContainsCredentials() {
        let logger = DebugLogger.shared
        logger.clear()
        defer { logger.clear() }
        logger.error("push", "Push failed using \(secrets[0])",
                     detail: "https://x-access-token:\(secrets[2])@github.com/o/r.git")
        let shown = logger.entries.map { ($0.message) + ($0.detail ?? "") }.joined()
        let exported = logger.exportText()
        for secret in secrets {
            XCTAssertFalse(shown.contains(secret))
            XCTAssertFalse(exported.contains(secret))
        }
        XCTAssertTrue(exported.contains("Push failed"))
    }
}


private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return storage }
    func mutate(_ body: (inout T) -> Void) { lock.lock(); body(&storage); lock.unlock() }
}

// MARK: - Clone destination (Obsidian's folder vs GitSync.md's)

final class CloneDestinationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloneDestinationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeFolder(_ components: String...) throws -> URL {
        let url = components.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testRepoNamedObsidianInAppFolderIsStillAppFolder() {
        // Only the parent folder counts, never the repo name.
        let destination = CloneDestination.classify(parent: nil)
        XCTAssertEqual(destination.kind, .appFolder)
        XCTAssertEqual(destination.label, String(localized: "On My iPhone › GitSync.md").forThisDevice)
        XCTAssertEqual(destination.path(folderName: "obsidian-notes").hasSuffix("› obsidian-notes"), true)
    }

    func testObsidianICloudPathIsObsidian() throws {
        let parent = try makeFolder("Mobile Documents", "iCloud~md~obsidian", "Documents")
        let destination = CloneDestination.classify(parent: parent)
        XCTAssertEqual(destination.kind, .obsidian)
        XCTAssertEqual(destination.label, "iCloud Drive › Obsidian")
    }

    func testParentWithChildVaultIsObsidian() throws {
        let parent = try makeFolder("Documents")
        _ = try makeFolder("Documents", "Existing Vault", ".obsidian")
        let destination = CloneDestination.classify(parent: parent)
        XCTAssertEqual(destination.kind, .obsidian)
        XCTAssertEqual(destination.label, String(localized: "On My iPhone › Obsidian").forThisDevice)
    }

    func testFolderNamedObsidianIsObsidian() throws {
        let parent = try makeFolder("Obsidian")
        XCTAssertEqual(CloneDestination.classify(parent: parent).kind, .obsidian)
    }

    func testUnknownDocumentsFolderIsOtherAndNeverGuessed() throws {
        let parent = try makeFolder("Documents")
        _ = try makeFolder("Documents", "plain-notes")
        let destination = CloneDestination.classify(parent: parent)
        XCTAssertEqual(destination.kind, .other)
        XCTAssertEqual(destination.label, CloneDestination.filesName(of: parent))
    }

    func testChoosingAVaultFolderItselfIsDetected() throws {
        let vault = try makeFolder("My Vault")
        XCTAssertFalse(CloneDestination.isVaultFolder(vault))
        _ = try makeFolder("My Vault", ".obsidian")
        XCTAssertTrue(CloneDestination.isVaultFolder(vault))
        // The folder that holds vaults is not itself a vault.
        XCTAssertFalse(CloneDestination.isVaultFolder(root))
    }

    func testChangingDestinationUpdatesLabelAndCloneTargetAndAvoidsClashes() throws {
        let first = try makeFolder("First")
        let second = try makeFolder("Obsidian")
        _ = try makeFolder("First", "notes")

        // In "First" the name is taken, so the clone target moves to notes-2.
        var destination = CloneDestination.classify(parent: first)
        var folderName = CloneDestination.availableFolderName("notes", in: first)
        XCTAssertEqual(destination.kind, .other)
        XCTAssertEqual(folderName, "notes-2")
        XCTAssertTrue(destination.path(folderName: folderName).hasSuffix("› notes-2"))

        // Changing to Obsidian's folder updates both together; "notes" is free there.
        destination = CloneDestination.classify(parent: second)
        folderName = CloneDestination.availableFolderName("notes", in: second)
        XCTAssertEqual(destination.kind, .obsidian)
        XCTAssertEqual(folderName, "notes")
        XCTAssertEqual(destination.path(folderName: folderName),
                       "Files › \(destination.label) › notes")

        // An existing folder is never the target.
        _ = try makeFolder("Obsidian", "notes")
        _ = try makeFolder("Obsidian", "notes-2")
        XCTAssertEqual(CloneDestination.availableFolderName("notes", in: second), "notes-3")
    }
}
