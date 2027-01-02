#if DEBUG
import SwiftUI
import UIKit
import Clibgit2
import Clibgit2Sys
import libgit2

// MARK: - Core Utilities

enum MarketingCapture {

    // MARK: Launch argument

    static var isActive: Bool {
        ProcessInfo.processInfo.arguments.contains("-MarketingCapture") &&
        value(for: "-MarketingCapture") == "1"
    }

    static var isFileBrowserUITestActive: Bool {
        ProcessInfo.processInfo.arguments.contains("-FileBrowserUITest")
    }

    /// Issue #19 clone-flow slice: seeds a credential-free bare git remote under
    /// the shared simulator temp area (`/tmp/syncmd-uitest-fixtures`) so the
    /// AddRepoView → manual URL → clone flow can run against a real local
    /// remote with `none` credentials — no network, no GitHub.
    static var isUITestCloneFixtureActive: Bool {
        ProcessInfo.processInfo.arguments.contains("-UITestCloneFixture")
    }

    /// Issue #19 conflict-resolver slice: seeds a real working copy whose local
    /// commit has diverged from its local bare remote, so an in-app pull
    /// reports divergence and an in-app merge produces a genuine conflict
    /// session for the ConflictEditorView.
    static var isUITestConflictFixtureActive: Bool {
        ProcessInfo.processInfo.arguments.contains("-UITestConflictFixture")
    }

    /// Obsidian connection confirmation slice: a signed-in GitHub vault with a
    /// pending handoff request. See `UITestObsidianConnectFixture`.
    static var isObsidianConnectFixtureActive: Bool {
        ProcessInfo.processInfo.arguments.contains("-UITestObsidianConnectFixture")
    }

    /// Local-only Git Tools regression scenarios, rebuilt on each launch.
    static var gitToolsUITestScenario: String? {
        value(for: "-UITestGitToolsFixture")
    }

    /// Relaunch without rebuilding the Git Tools fixture (see `seedUITestGitToolsFixture`).
    static var keepsExistingFixture: Bool {
        value(for: "-UITestKeepFixture") == "1"
    }

    static var isBookmarkRecoveryFixture: Bool {
        ["bookmark-direct", "bookmark-parent", "bookmark-discovery", "bookmark-resume"]
            .contains(gitToolsUITestScenario ?? "")
    }

    static var allowsFixtureStatusRefresh: Bool {
        gitToolsUITestScenario == "external-commit" || gitToolsUITestScenario == "external-branch"
            || gitToolsUITestScenario == "issues-65-67"
            || isBookmarkRecoveryFixture
    }

    /// Issue #324 SSH host-key trust slice: `seed` clears and seeds the trust
    /// store and inventory, `keep` leaves the persisted trust store alone so a
    /// relaunch can prove removals persist. See `UITestSSHHostKeyFixture`.
    static var sshHostKeyFixtureMode: String? {
        value(for: "-UITestSSHHostKeyFixture")
    }

    static var usesSeededData: Bool {
        sshHostKeyFixtureMode != nil
            || isActive || isFileBrowserUITestActive
            || isUITestCloneFixtureActive || isUITestConflictFixtureActive
            || gitToolsUITestScenario != nil || isObsidianConnectFixtureActive
    }

    private static func value(for key: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: key), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    /// Repositories the picker lists under `-UITestGitHubRepos`.
    static var sampleGitHubRepos: [GitHubRepo] {
        func repo(_ id: Int64, _ owner: String, _ name: String, private isPrivate: Bool,
                  sizeKB: Int, language: String?, daysAgo: Double) -> GitHubRepo {
            let updated = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-daysAgo * 86_400))
            return GitHubRepo(
                id: id, name: name, fullName: "\(owner)/\(name)", description: nil,
                isPrivate: isPrivate, htmlURL: "https://github.com/\(owner)/\(name)",
                defaultBranch: "main", updatedAt: updated,
                owner: GitHubRepo.Owner(login: owner), size: sizeKB, language: language
            )
        }
        return [
            repo(1, "sample-developer", "second-brain", private: true, sizeKB: 2_400, language: nil, daysAgo: 0.1),
            repo(2, "sample-developer", "reading-vault", private: true, sizeKB: 4_100, language: nil, daysAgo: 3),
            repo(3, "sample-developer", "work-notes", private: true, sizeKB: 215_000, language: "Markdown", daysAgo: 7),
            repo(4, "sample-developer", "vault-templates", private: false, sizeKB: 18, language: nil, daysAgo: 60),
            repo(5, "sample-developer", "dotfiles", private: false, sizeKB: 6, language: "Shell", daysAgo: 240),
            repo(6, "sample-org", "team-handbook", private: true, sizeKB: 9_800, language: nil, daysAgo: 2),
        ]
    }

    // MARK: Locale

    static var localeFolder: String {
        if let explicit = value(for: "-MarketingLocale") {
            return explicit
        }
        return Locale.current.language.languageCode?.identifier
            ?? Locale.current.identifier
    }

    static var formFactor: String {
        value(for: "-MarketingFormFactor") ?? "iphone"
    }

    static var captureLimit: Int {
        formFactor == "ipad" ? 4 : 10
    }

    // MARK: Notifications

    static let dismissSheetNotification = Notification.Name("MarketingCapture.dismissSheet")
    static let showGitSheetNotification = Notification.Name("MarketingCapture.showGitSheet")
    static let showSettingsNotification = Notification.Name("MarketingCapture.showSettings")

    // MARK: Output

    static var outputRoot: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = docs
            .appendingPathComponent("marketing", isDirectory: true)
            .appendingPathComponent(formFactor, isDirectory: true)
            .appendingPathComponent(localeFolder, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func writePNG(_ image: UIImage, name: String) {
        let url = outputRoot.appendingPathComponent("\(name).png")
        guard let data = image.pngData() else {
            print("[MarketingCapture] failed to encode \(name)")
            return
        }
        do {
            try data.write(to: url, options: .atomic)
            print("[MarketingCapture] wrote \(url.path)")
        } catch {
            print("[MarketingCapture] write failed: \(error)")
        }
    }

    static func writeSentinel() {
        let url = outputRoot.appendingPathComponent("_done")
        try? Data().write(to: url)
    }

    // MARK: Window snapshot

    @MainActor
    static func snapshotKeyWindow() -> UIImage? {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow })
        else { return nil }

        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        return renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
    }
}

// MARK: - Capture Step

struct CaptureStep {
    let name: String
    let navigate: @MainActor () -> Void
    let settle: Duration
    let cleanup: (@MainActor () -> Void)?

    init(
        name: String,
        settle: Duration = .milliseconds(1800),
        navigate: @escaping @MainActor () -> Void,
        cleanup: (@MainActor () -> Void)? = nil
    ) {
        self.name = name
        self.navigate = navigate
        self.settle = settle
        self.cleanup = cleanup
    }
}

// MARK: - Coordinator

@MainActor
final class MarketingCaptureCoordinator {
    static let shared = MarketingCaptureCoordinator()
    private init() {}

    var hasStarted = false

    func run(steps: [CaptureStep]) async {
        print("[MarketingCapture] run for locale=\(MarketingCapture.localeFolder)")

        for step in steps {
            step.navigate()
            try? await Task.sleep(for: step.settle)

            guard let image = MarketingCapture.snapshotKeyWindow() else {
                print("[MarketingCapture] snapshot failed: \(step.name)")
                continue
            }
            MarketingCapture.writePNG(image, name: step.name)

            if let cleanup = step.cleanup {
                cleanup()
                try? await Task.sleep(for: .milliseconds(900))
            }
        }

        MarketingCapture.writeSentinel()
        print("[MarketingCapture] done for locale=\(MarketingCapture.localeFolder)")
    }
}

// MARK: - Demo Data Seeder

@MainActor
enum MarketingDemoSeeder {

    /// `-UITestSignInExpired`: a sample vault (no real repository) whose GitHub
    /// sign-in is expired, so Home shows "Sync is paused". Own temp inventory.
    static func signInExpiredAppStateIfRequested() -> AppState? {
        guard ProcessInfo.processInfo.arguments.contains("-UITestSignInExpired") else { return nil }
        let inventoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("pat-expired-qa/repos.json")
        try? FileManager.default.removeItem(at: inventoryURL)
        let repo = RepoConfig(
            repoURL: "https://example.com/sample/notes.git",
            branch: "main",
            authorName: "Sample",
            authorEmail: "sample@example.com",
            vaultFolderName: "sample-notes"
        )
        do {
            try RepoPersistenceStore().replaceAll([repo], at: inventoryURL)
        } catch {
            preconditionFailure("Could not seed sign-in expired fixture: \(error)")
        }
        let defaults = UserDefaults.standard
        defaults.set([repo.id.uuidString], forKey: "syncStates.authExpiredRepoIDs.v1")
        defaults.set(Date(), forKey: "syncStates.authExpiredAt.v1")
        return AppState(reposFileURL: inventoryURL)
    }

    /// Real native repository plus malformed persisted bookmark. Construction of
    /// the returned state exercises Foundation resolution and normal cold-load
    /// validation; resume deliberately keeps the renewed picker grant/inventory.
    static func bookmarkRecoveryAppStateIfRequested() -> AppState? {
        guard MarketingCapture.isBookmarkRecoveryFixture else { return nil }
        #if !targetEnvironment(simulator)
        precondition(Bundle.main.bundleIdentifier == "bontecou.Sync-md.prqa", "Bookmark QA requires the isolated QA app")
        #endif
        let inventoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("pr47-qa/repos.json")
        do {
            if MarketingCapture.gitToolsUITestScenario != "bookmark-resume" {
                try? FileManager.default.removeItem(at: inventoryURL)
                let seed = AppState(reposFileURL: inventoryURL, loadPersistedState: false)
                seedUITestGitToolsFixture(into: seed, scenario: "dirty")
                guard var config = seed.repos.first else { preconditionFailure("Missing native bookmark fixture") }
                config.customVaultBookmarkData = Data("PR47 deliberately malformed bookmark".utf8)
                config.customLocationIsParent = MarketingCapture.gitToolsUITestScenario == "bookmark-parent"
                config.customVaultRelativePath = MarketingCapture.gitToolsUITestScenario == "bookmark-discovery"
                    ? "git-tools-fixture" : nil
                try RepoPersistenceStore().replaceAll([config], at: inventoryURL)
            }
            precondition(FileManager.default.fileExists(atPath: inventoryURL.path), "Prepare the bookmark fixture before resuming")
            return AppState(reposFileURL: inventoryURL)
        } catch {
            preconditionFailure("Could not prepare isolated bookmark fixture: \(error)")
        }
    }

    /// Cancellation QA uses a real native repo and its own inventory, never the
    /// shipping account/store. The UI explicitly acquires/releases its lease.
    static func pullCancellationAppStateIfRequested() -> AppState? {
        guard MarketingCapture.gitToolsUITestScenario == "pull-cancel" else { return nil }
        // The simulator UI-test app uses the shipping bundle id; the isolated
        // QA bundle is only required on physical devices.
        #if !targetEnvironment(simulator)
        precondition(Bundle.main.bundleIdentifier == "bontecou.Sync-md.prqa")
        #endif
        let inventoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("pr44-qa/repos.json")
        try? FileManager.default.removeItem(at: inventoryURL)
        let state = AppState(reposFileURL: inventoryURL, loadPersistedState: false)
        // Seed before ContentView chooses onboarding vs Home. Relying on its
        // onAppear races that first routing decision on physical cold launches.
        seedUITestGitToolsFixture(into: state, scenario: "pull-cancel")
        return state
    }

    /// External-client fixtures must not load or reconcile the user's inventory.
    static func externalRefreshAppStateIfRequested() -> AppState? {
        guard MarketingCapture.gitToolsUITestScenario == "external-commit"
                || MarketingCapture.gitToolsUITestScenario == "external-branch" else { return nil }
        let inventoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("pr46-qa/repos.json")
        try? FileManager.default.removeItem(at: inventoryURL)
        return AppState(reposFileURL: inventoryURL, loadPersistedState: false)
    }

    /// Exercise a real post-ref SAFE-checkout race through the normal foreground
    /// runner. The fixture has no credentials/network and never loads user repos.
    static func checkoutRaceAppStateIfRequested() -> AppState? {
        // "checkout-partial" (issue #130): two incoming files, one of which is
        // written concurrently; the other must still be checked out.
        guard MarketingCapture.gitToolsUITestScenario == "checkout-incomplete"
                || MarketingCapture.gitToolsUITestScenario == "checkout-partial" else { return nil }
        let inventoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("pr45-qa/repos.json")
        // Every launch starts from one fixture inventory, rather than merging
        // random IDs from prior runs into the persistence store after Pull.
        try? FileManager.default.removeItem(at: inventoryURL)
        return AppState(gitRepositoryFactory: { url in
            LocalGitService(localURL: url, pullOnlyBeforeFinalCheckout: {
                guard url.lastPathComponent == "git-tools-fixture" else { return }
                try? "# Hello\n\nPR45 concurrent local edit preserved.\n".write(
                    to: url.appendingPathComponent("notes/hello.md"), atomically: true, encoding: .utf8
                )
            })
        }, reposFileURL: inventoryURL, loadPersistedState: false)
    }

    static func seed(into state: AppState) {
        // UI-test local-git fixture modes (Issue #19 clone-flow and
        // conflict-resolver slices). These build REAL on-disk git fixtures and
        // replace the marketing demo state entirely.
        if MarketingCapture.isUITestCloneFixtureActive {
            seedUITestCloneFixture(into: state)
            return
        }
        if MarketingCapture.isUITestConflictFixtureActive {
            seedUITestConflictFixture(into: state)
            return
        }
        if MarketingCapture.isObsidianConnectFixtureActive {
            UITestObsidianConnectFixture.seed(into: state)
            return
        }
        if let mode = MarketingCapture.sshHostKeyFixtureMode {
            UITestSSHHostKeyFixture.seed(into: state, mode: mode)
            return
        }

        if MarketingCapture.isBookmarkRecoveryFixture {
            // The app initializer already cold-loaded the private inventory.
            // Re-seeding here would mask lost metadata and destroy recovery.
            state.isSignedIn = false
            state.hasCompletedOnboarding = true
            state.hasSeenOnboarding = true
            state.isDemoMode = false
            return
        }
        if MarketingCapture.gitToolsUITestScenario == "pull-cancel" {
            // The isolated initializer already seeded this native working copy.
            return
        }
        if let scenario = MarketingCapture.gitToolsUITestScenario {
            seedUITestGitToolsFixture(into: state, scenario: scenario)
            return
        }

        // Auth state
        state.isSignedIn = true
        state.hasCompletedOnboarding = true
        state.hasSeenOnboarding = true
        state.gitHubUsername = "sample-developer"
        state.gitHubDisplayName = "Sample Developer"
        state.gitHubAvatarURL = ""
        state.defaultAuthorName = "Sample Developer"
        state.defaultAuthorEmail = "developer@example.com"
        state.isDemoMode = false

        // --- Repos ---

        let primaryVaultFolderName = MarketingCapture.isFileBrowserUITestActive
            ? "file-browser-ui-test"
            : "second-brain"
        let repo1 = RepoConfig(
            repoURL: "https://github.com/example/second-brain.git",
            branch: "main",
            authorName: "Sample Developer",
            authorEmail: "developer@example.com",
            vaultFolderName: primaryVaultFolderName,
            gitState: GitState(
                commitSHA: "a3f8c1d4e7b2a5f8c1d4e7b2a5f8c1d4e7b2a5f8",
                treeSHA: "b2a5f8c1d4e7b2a5f8c1d4e7b2a5f8c1d4e7b2a5",
                branch: "main",
                blobSHAs: [
                    "README.md": "abc123",
                    "inbox/new-idea.md": "def456",
                    "projects/app-launch.md": "ghi789",
                    "notes/meeting-notes.md": "jkl012",
                    "archive/old-draft.md": "mno345",
                    "templates/daily.md": "pqr678",
                    "references/bookmarks.md": "stu901",
                ],
                lastSyncDate: Date().addingTimeInterval(-180)
            )
        )

        let repo2 = RepoConfig(
            repoURL: "https://github.com/example/engineering-docs.git",
            branch: "main",
            authorName: "Sample Developer",
            authorEmail: "developer@example.com",
            vaultFolderName: "engineering-docs",
            gitState: GitState(
                commitSHA: "c7d9e2f4a6b8c0d2e4f6a8b0c2d4e6f8a0b2c4d6",
                treeSHA: "d2e4f6a8b0c2d4e6f8a0b2c4d6e8f0a2b4c6d8e0",
                branch: "main",
                blobSHAs: [
                    "README.md": "xyz123",
                    "api/endpoints.md": "xyz456",
                ],
                lastSyncDate: Date().addingTimeInterval(-3600)
            )
        )

        let repo3 = RepoConfig(
            repoURL: "https://github.com/example-team/team-wiki.git",
            branch: "main",
            authorName: "Sample Developer",
            authorEmail: "developer@example.com",
            vaultFolderName: "team-wiki",
            gitState: GitState(
                commitSHA: "e4f6a8b0c2d4e6f8a0b2c4d6e8f0a2b4c6d8e0f2",
                treeSHA: "f6a8b0c2d4e6f8a0b2c4d6e8f0a2b4c6d8e0f2a4",
                branch: "main",
                blobSHAs: [
                    "README.md": "aaa111",
                    "onboarding/guide.md": "bbb222",
                ],
                lastSyncDate: Date().addingTimeInterval(-300)
            )
        )

        state.repos = [repo1, repo2, repo3]

        // --- Per-repo runtime state ---

        let r1 = repo1.id
        let r2 = repo2.id
        let r3 = repo3.id

        state.changeCounts = [r1: 4, r2: 1, r3: 0]

        state.syncStateByRepo = [
            r1: .ahead,
            r2: .behind,
            r3: .upToDate,
        ]

        // Status entries
        state.statusEntriesByRepo[r1] = [
            GitStatusEntry(path: "inbox/new-idea.md", indexStatus: nil, workTreeStatus: .untracked),
            GitStatusEntry(path: "projects/app-launch.md", indexStatus: .modified, workTreeStatus: nil),
            GitStatusEntry(path: "notes/meeting-notes.md", indexStatus: nil, workTreeStatus: .modified),
            GitStatusEntry(path: "archive/old-draft.md", indexStatus: .deleted, workTreeStatus: nil),
        ]

        state.statusEntriesByRepo[r2] = [
            GitStatusEntry(path: "api/endpoints.md", indexStatus: nil, workTreeStatus: .modified),
        ]

        // Branches for repo1
        state.branchesByRepo[r1] = BranchInventory(
            local: [
                GitBranchInfo(
                    name: "refs/heads/main", shortName: "main",
                    scope: .local, isCurrent: true,
                    upstreamShortName: "origin/main",
                    aheadBy: 2, behindBy: 0
                ),
                GitBranchInfo(
                    name: "refs/heads/feature/templates", shortName: "feature/templates",
                    scope: .local, isCurrent: false,
                    upstreamShortName: nil,
                    aheadBy: nil, behindBy: nil
                ),
                GitBranchInfo(
                    name: "refs/heads/fix/sync-conflict", shortName: "fix/sync-conflict",
                    scope: .local, isCurrent: false,
                    upstreamShortName: "origin/fix/sync-conflict",
                    aheadBy: 1, behindBy: 0
                ),
            ],
            remote: [
                GitBranchInfo(
                    name: "refs/remotes/origin/main", shortName: "origin/main",
                    scope: .remote, isCurrent: false,
                    upstreamShortName: nil,
                    aheadBy: nil, behindBy: nil
                ),
            ],
            detachedHeadOID: nil
        )

        // Stashes for repo1
        state.stashesByRepo[r1] = [
            GitStashEntry(index: 0, oid: "abc123def456", message: "WIP: reorganize project templates"),
        ]

        // Tags for repo1
        state.tagsByRepo[r1] = [
            GitTag(
                name: "refs/tags/v1.0.0", oid: "aaa111bbb222",
                kind: .annotated, message: "Initial release",
                targetOID: "a3f8c1d4e7b2a5f8"
            ),
            GitTag(
                name: "refs/tags/v1.1.0", oid: "ccc333ddd444",
                kind: .lightweight, message: nil,
                targetOID: "c7d9e2f4a6b8c0d2"
            ),
        ]

        // Diff for repo1 — realistic markdown checklist update
        let patchText = [
            "diff --git a/projects/app-launch.md b/projects/app-launch.md",
            "index a1b2c3d..e5f6a7b 100644",
            "--- a/projects/app-launch.md",
            "+++ b/projects/app-launch.md",
            "@@ -1,12 +1,16 @@",
            " # App Launch Checklist",
            " ",
            "-## Status: Planning",
            "+## Status: In Progress",
            " ",
            " ### Pre-Launch",
            "-- [ ] Finalize landing page copy",
            "-- [ ] Set up analytics dashboard",
            "+- [x] Finalize landing page copy",
            "+- [x] Set up analytics dashboard",
            "+- [x] Configure CI/CD pipeline",
            " - [ ] Write press kit",
            "+- [ ] Submit to App Store",
            " ",
            " ### Post-Launch",
            " - [ ] Monitor crash reports",
            " - [ ] Gather user feedback",
            "+- [ ] Plan v1.1 features",
            "+- [ ] Write changelog",
        ].joined(separator: "\n")

        state.diffByRepo[r1] = UnifiedDiffResult(
            files: [
                GitFileDiff(
                    path: "projects/app-launch.md",
                    oldPath: nil,
                    newPath: nil,
                    changeType: .modified,
                    isBinary: false,
                    patch: patchText
                ),
            ],
            rawPatch: patchText
        )

        // Public, fictional files for deterministic file-browser/editor shots.
        // `-UITestResetFileSort` clears the saved file sort so a first launch
        // starts from the default; a relaunch without it keeps the saved choice.
        if MarketingCapture.isFileBrowserUITestActive,
           ProcessInfo.processInfo.arguments.contains("-UITestResetFileSort") {
            UserDefaults.standard.removeObject(forKey: FileBrowserView.sortFieldKey)
            UserDefaults.standard.removeObject(forKey: FileBrowserView.sortAscendingKey)
        }

        let fileManager = FileManager.default
        let vaultDirectory = repo1.defaultVaultURL
        let gitDirectory = vaultDirectory.appendingPathComponent(".git", isDirectory: true)
        let projectDirectory = vaultDirectory.appendingPathComponent("projects", isDirectory: true)
        let notesDirectory = vaultDirectory.appendingPathComponent("notes", isDirectory: true)
        let deepDirectory = projectDirectory.appendingPathComponent("mobile/client/screens", isDirectory: true)

        do {
            if MarketingCapture.isFileBrowserUITestActive,
               fileManager.fileExists(atPath: vaultDirectory.path) {
                try fileManager.removeItem(at: vaultDirectory)
            }
            try fileManager.createDirectory(at: gitDirectory, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: notesDirectory, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: deepDirectory, withIntermediateDirectories: true)
            try "# App Launch\n\n## Status: In Progress\n\n- [x] Configure CI/CD\n- [ ] Submit to App Store\n"
                .write(
                    to: projectDirectory.appendingPathComponent("app-launch.md"),
                    atomically: true,
                    encoding: .utf8
                )
            try "# Deep Note\n\nNested file-browser regression fixture.\n"
                .write(
                    to: deepDirectory.appendingPathComponent("deep-note.md"),
                    atomically: true,
                    encoding: .utf8
                )
            // Root files with fixed modification dates (alpha.md older than
            // zeta.md) so sort-order checks do not depend on seeding time.
            for (name, time) in [("alpha.md", 1_577_836_800.0), ("zeta.md", 1_704_067_200.0)] {
                let url = vaultDirectory.appendingPathComponent(name)
                try "# \(name)\n".write(to: url, atomically: true, encoding: .utf8)
                try fileManager.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: url.path)
            }
            if ProcessInfo.processInfo.arguments.contains("-UITestTemplates") {
                let templates = vaultDirectory.appendingPathComponent("templates", isDirectory: true)
                try fileManager.createDirectory(at: templates, withIntermediateDirectories: true)
                try "# {{title}}\n\nDate: {{date}} {{time}}\n\n## Agenda\n"
                    .write(to: templates.appendingPathComponent("meeting.md"), atomically: true, encoding: .utf8)
            }
            try "# Meeting Notes\n\nSample notes for the GitSync.md screenshot demo.\n"
                .write(
                    to: notesDirectory.appendingPathComponent("meeting-notes.md"),
                    atomically: true,
                    encoding: .utf8
                )
        } catch {
            assertionFailure("Could not create seeded file-browser data: \(error)")
        }

        // Offline stand-ins for GitHub-backed flows, so UI tests and QA can
        // reach them without an account or network.
        if ProcessInfo.processInfo.arguments.contains("-UITestGitHubRepos") {
            state.gitHubRepos = MarketingCapture.sampleGitHubRepos
        }
        if ProcessInfo.processInfo.arguments.contains("-UITestAuthExpired") {
            let cloned = state.repos.filter(\.isCloned).map(\.id)
            Task { @MainActor in state.markAuthExpired(repoIDs: cloned) }
        }
    }

    // MARK: - UI-Test Local Git Fixtures (Issue #19)

    /// Signed-out, onboarded, empty repo list plus a real bare git remote on
    /// disk. The UI test walks AddRepoView → manual URL entry → clone against
    /// the local `file://` remote with `none` credentials. Author defaults are
    /// seeded so the Add form is submittable without typing identity fields.
    private static func seedUITestCloneFixture(into state: AppState) {
        do {
            try UITestGitFixtures.resetFixtureArea()
            try UITestGitFixtures.commitToBare(
                atPath: UITestGitFixtures.cloneBareRemotePath,
                files: [
                    "README.md": Data("# Bare Remote\n\nCredential-free local clone fixture for UI tests.\n".utf8),
                    "notes/hello.md": Data("# Hello\n\nSeeded inside the bare remote.\n".utf8),
                ],
                message: "Base commit for clone UI test"
            )
        } catch {
            assertionFailure("UITest clone fixture seeding failed: \(error)")
        }

        state.isSignedIn = false
        state.hasCompletedOnboarding = true
        state.hasSeenOnboarding = true
        state.gitHubUsername = ""
        state.gitHubDisplayName = ""
        state.gitHubAvatarURL = ""
        state.defaultAuthorName = "Sample Developer"
        state.defaultAuthorEmail = "developer@example.com"
        state.isDemoMode = false
        state.repos = []
    }

    /// Real repository and stash with a credential-free file remote. The
    /// syncing scenario holds only the UI's busy state (no transport in flight),
    /// making operation-disable assertions deterministic without timing races.
    private static func seedUITestGitToolsFixture(into state: AppState, scenario: String) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let vaultURL = documents.appendingPathComponent("git-tools-fixture", isDirectory: true)
        let remotePath = UITestGitFixtures.gitToolsBareRemotePath
        let isDirty = scenario == "dirty" || scenario == "ahead-dirty" || scenario == "syncing" || scenario == "pull-cancel"
        var files = [
            "README.md": Data("# Git Tools Fixture\n\nBase note.\n".utf8),
            "notes/hello.md": Data("# Hello\n\nBase remote note.\n".utf8),
        ]

        // Issues #65/#66/#67: committed dotfiles, an unfetched remote commit and
        // a stale index.lock left by an interrupted operation.
        let isIssueQA = scenario == "issues-65-67"
        if isIssueQA {
            files[".gitignore"] = Data("*.tmp\n".utf8)
            files[".obsidian/app.json"] = Data("{\n  \"livePreview\": true\n}\n".utf8)
        }
        // Issue #137: another device stopped tracking Obsidian's workspace file
        // (deleted it and added it to .gitignore) while this vault, one commit
        // behind, has a local edit to it.
        let isIncomingUntrack = scenario == "incoming-untrack"
        // Issue #132: a tracked device-specific Obsidian layout file with a
        // local edit, as Obsidian leaves it after opening the vault.
        let isWorkspaceFile = scenario == "workspace-file"
        let workspacePath = ".obsidian/workspace-mobile.json"
        if isIncomingUntrack || isWorkspaceFile {
            files[".obsidian/app.json"] = Data("{}\n".utf8)
            files[workspacePath] = Data("{\n  \"active\": \"README.md\"\n}\n".utf8)
        }

        // Git LFS endpoint approval: the repository's .lfsconfig names a server
        // that is not its origin; the remote's next commit adds an LFS pointer.
        let isLFSEndpoint = scenario == "lfs-endpoint"
        if isLFSEndpoint {
            files[".lfsconfig"] = Data("[lfs]\n\turl = https://lfs.example.invalid/sample\n".utf8)
            // Every run starts with the endpoint not approved.
            GitLFSEndpointApprovalStore.shared.revoke(URL(string: "https://lfs.example.invalid/sample")!, repository: vaultURL)
        }

        // Push address approval: a commit waits to be pushed, and the Git
        // configuration names a push server other than the saved address's.
        // `discover-push-server` leaves the same folder unadded, for discovery.
        let isPushServer = scenario == "push-server" || scenario == "discover-push-server"

        // Large files screen: a pointer whose contents are missing, a lock held
        // by someone else, and new files that need an LFS choice.
        let isLFSFiles = scenario == "lfs-files"
        if isLFSFiles {
            files[".lfsconfig"] = Data("[lfs]\n\turl = \(UITestLFSServer.endpoint.absoluteString)\n".utf8)
            files[".gitattributes"] = Data("*.zip filter=lfs diff=lfs merge=lfs -text lockable\n".utf8)
            files[UITestLFSServer.lockedPath] = Data(UITestLFSServer.pointer.serializedString.utf8)
            GitLFSEndpointApprovalStore.shared.approve(UITestLFSServer.endpoint, repository: vaultURL)
            UITestLFSServer.start()
        }

        do {
            // `-UITestKeepFixture 1` reuses the vault and remote an earlier
            // launch built, so a test can relaunch after the app was killed
            // mid-pull and look at what that left behind.
            let keepsExistingFixture = MarketingCapture.keepsExistingFixture
                && FileManager.default.fileExists(atPath: vaultURL.appendingPathComponent(".git").path)
            if !keepsExistingFixture {
                // A fresh fixture starts with an empty debug log and no
                // leftover pull breadcrumbs from an earlier run.
                _ = PullBreadcrumbs.takeInterrupted()
                DebugLogger.shared.clear()
                try UITestGitFixtures.resetFixtureArea()
                try UITestGitFixtures.commitToBare(atPath: remotePath, files: files, message: "Base state")
                try UITestGitFixtures.clone(fromBareAtPath: remotePath, toWorktreeAtPath: vaultURL.path)
                try UITestGitFixtures.seedBranchAndStash(atPath: vaultURL.path)

                if scenario == "ahead" || scenario == "diverged" || scenario == "ahead-dirty" || isPushServer {
                    try UITestGitFixtures.commitWorktreeFiles(
                        atPath: vaultURL.path,
                        files: ["README.md": Data("# Git Tools Fixture\n\nCommitted local note.\n".utf8)],
                        message: "Local note"
                    )
                }
                if scenario == "behind" || scenario == "diverged" || scenario == "checkout-incomplete"
                    || scenario == "detached-head" || scenario == "stale-worktree" || scenario == "checkout-partial"
                    || isLFSEndpoint {
                    if isLFSEndpoint {
                        let sample = Data("sample lfs object\n".utf8)
                        files["Manual.pdf"] = Data(GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: sample), size: Int64(sample.count)).serializedString.utf8)
                    }
                    files["notes/hello.md"] = Data("# Hello\n\nUpdated remote note.\n".utf8)
                    if scenario == "checkout-partial" {
                        files["README.md"] = Data("# Git Tools Fixture\n\nUpdated remote readme.\n".utf8)
                    }
                    try UITestGitFixtures.commitToBare(atPath: remotePath, files: files, message: "Remote note")
                    try UITestGitFixtures.fetchOrigin(atPath: vaultURL.path)
                }
                if isIncomingUntrack {
                    files[workspacePath] = nil
                    files[".gitignore"] = Data("/.obsidian/workspace*.json\n".utf8)
                    try UITestGitFixtures.commitToBare(atPath: remotePath, files: files, message: "Stop tracking .obsidian/workspace*.json")
                    try UITestGitFixtures.fetchOrigin(atPath: vaultURL.path)
                    try Data("{\n  \"active\": \"notes/hello.md\"\n}\n".utf8)
                        .write(to: vaultURL.appendingPathComponent(workspacePath))
                }
                if isIssueQA {
                    files["notes/hello.md"] = Data("# Hello\n\nUnfetched remote note.\n".utf8)
                    try UITestGitFixtures.commitToBare(atPath: remotePath, files: files, message: "Unfetched remote note")
                    let lockURL = vaultURL.appendingPathComponent(".git/index.lock")
                    try Data("interrupted writer\n".utf8).write(to: lockURL)
                    try FileManager.default.setAttributes(
                        [.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: lockURL.path
                    )
                }
                if scenario == "stale-worktree" {
                    try UITestGitFixtures.moveBranchToOriginWithoutCheckout(atPath: vaultURL.path)
                }
                // Issue #201: another machine pushed a new branch after this vault
                // was cloned. It is not fetched yet, so it appears only after Fetch.
                if scenario == "remote-branch" {
                    var desktopFiles = files
                    desktopFiles["notes/desktop.md"] = Data("# Desktop\n\nWritten on the desktop branch.\n".utf8)
                    try UITestGitFixtures.commitToBare(
                        atPath: remotePath, files: desktopFiles, message: "Desktop branch note", branch: "desktop/feature-x"
                    )
                }
                if isPushServer {
                    try UITestGitFixtures.setPushURL("https://push.example.invalid/sample.git", atPath: vaultURL.path)
                }
                if isDirty {
                    try Data("# Git Tools Fixture\n\nUnstaged local note.\n".utf8)
                        .write(to: vaultURL.appendingPathComponent("README.md"))
                }
                if isWorkspaceFile {
                    try Data("{\n  \"active\": \"notes/hello.md\"\n}\n".utf8)
                        .write(to: vaultURL.appendingPathComponent(workspacePath))
                }
                if isLFSFiles {
                    for (path, size) in [("Field guide.pdf", 480_000), ("scan.pdf", 220_000), ("clip.mov", 1_900_000)] {
                        try Data(repeating: 0xA5, count: size).write(to: vaultURL.appendingPathComponent(path))
                    }
                }
            }

            let headSHA = try UITestGitFixtures.headHexSHA(atPath: vaultURL.path)
            // The simulator test runner can inspect the actual index, refs,
            // objects, and working files, rather than trusting UI counters.
            try vaultURL.path.write(
                toFile: UITestGitFixtures.rootPath + "/git-tools-worktree-path",
                atomically: true,
                encoding: .utf8
            )

            state.isSignedIn = false
            state.hasCompletedOnboarding = true
            state.hasSeenOnboarding = true
            state.isDemoMode = false
            if scenario == "discover-push-server" {
                state.defaultAuthorName = "Sample Developer"
                state.defaultAuthorEmail = "developer@example.com"
                state.repos = []
                #if targetEnvironment(simulator)
                // Discovery lists every working copy in Documents, so remove the
                // ones left by unit tests and other fixtures. Simulator only: on
                // a phone these would be someone's vaults.
                let fixtureID = AppState.canonicalFilePath(for: vaultURL)
                for leftover in GitRepoScanner.discoverRepositories(root: documents) where leftover.id != fixtureID {
                    try FileManager.default.removeItem(at: leftover.url)
                }
                #endif
                return
            }
            let repo = RepoConfig(
                repoURL: "file://" + remotePath,
                branch: "main",
                authorName: "Sample Developer",
                authorEmail: "developer@example.com",
                vaultFolderName: "git-tools-fixture",
                authMethod: .none,
                gitState: GitState(
                    commitSHA: headSHA, treeSHA: "", branch: "main", blobSHAs: [:],
                    lastSyncDate: .distantPast
                )
            )
            state.repos = [repo]
            state.changeCounts = [repo.id: isDirty || isIncomingUntrack || isWorkspaceFile ? 1 : 0]
            state.statusEntriesByRepo = [repo.id: isDirty ? [
                GitStatusEntry(path: "README.md", indexStatus: nil, workTreeStatus: .modified)
            ] : isIncomingUntrack || isWorkspaceFile ? [
                GitStatusEntry(path: workspacePath, indexStatus: nil, workTreeStatus: .modified)
            ] : []]
            let syncState: RepoSyncState
            switch scenario {
            case "ahead", "ahead-dirty", "push-server": syncState = .ahead
            case "behind", "lfs-endpoint", "checkout-incomplete", "checkout-partial", "detached-head", "incoming-untrack": syncState = .behind
            case "diverged": syncState = .diverged
            default: syncState = .upToDate
            }
            state.syncStateByRepo = [repo.id: syncState]
            if scenario == "pull-cancel" { _ = state.saveRepos() }
            // Mutate the real repository without using AppState's Git actions or
            // publishing its new HEAD/branch. Normal Vault-on-appear status
            // refresh must discover this independently, like another Git client.
            if scenario == "external-commit" {
                try UITestGitFixtures.commitWorktreeFiles(
                    atPath: vaultURL.path,
                    files: ["notes/hello.md": Data("# Hello\n\nPR46 external committed note.\n".utf8)],
                    message: "PR46 external commit"
                )
            } else if scenario == "external-branch" {
                try UITestGitFixtures.selectExistingFeatureHEAD(atPath: vaultURL.path)
            } else if scenario == "detached-head" {
                try UITestGitFixtures.detachHEAD(atPath: vaultURL.path)
            }
            if scenario == "syncing" {
                state.isSyncing = true
                state.syncingRepoID = repo.id
                state.syncProgress = "UI test synchronization in progress"
            }
        } catch {
            assertionFailure("UITest Git Tools fixture seeding failed: \(error)")
        }
    }

    /// One seeded repo whose vault is a real git working copy with a local
    /// commit ("ours") diverged from its local bare remote ("theirs"). A pull
    /// classifies as diverged; merging produces a genuine conflict session in
    /// `notes/shared.md` for the ConflictEditorView flow.
    private static func seedUITestConflictFixture(into state: AppState) {
        // Every run starts with the commit sheet's default ("Push right after" on),
        // whatever an earlier run left saved.
        UserDefaults.standard.removeObject(forKey: "commitSheet.pushRightAfter")
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let vaultPath = documents
            .appendingPathComponent(UITestGitFixtures.conflictVaultFolderName, isDirectory: true)
            .path

        var headSHA: String?
        do {
            try UITestGitFixtures.resetFixtureArea()

            // 1. Base state on the bare remote.
            try UITestGitFixtures.commitToBare(
                atPath: UITestGitFixtures.conflictBareRemotePath,
                files: UITestGitFixtures.conflictFiles(base: true),
                message: "Base state"
            )

            // 2. Clone the working copy (origin/main = base).
            try UITestGitFixtures.clone(
                fromBareAtPath: UITestGitFixtures.conflictBareRemotePath,
                toWorktreeAtPath: vaultPath
            )

            // 3. Advance the remote (theirs) — fixture construction commits
            //    directly into the local bare repo; nothing is pushed.
            try UITestGitFixtures.commitToBare(
                atPath: UITestGitFixtures.conflictBareRemotePath,
                files: UITestGitFixtures.conflictFiles(base: false, ours: false),
                message: "Remote edit to shared note"
            )

            // 4. Local commit (ours) in the working copy.
            try UITestGitFixtures.commitWorktreeFiles(
                atPath: vaultPath,
                files: UITestGitFixtures.conflictFiles(base: false, ours: true),
                message: "Local edit to shared note"
            )

            // 5. Fetch so origin/main reflects the remote side (local transport).
            try UITestGitFixtures.fetchOrigin(atPath: vaultPath)

            // `-UITestRejectPush`: a leftover lock on the remote's branch ref
            // makes every push to it fail while fetches keep working, like a
            // remote that refuses the push.
            if ProcessInfo.processInfo.arguments.contains("-UITestRejectPush") {
                try Data().write(to: URL(fileURLWithPath: UITestGitFixtures.conflictBareRemotePath + "/refs/heads/main.lock"))
            }

            headSHA = try UITestGitFixtures.headHexSHA(atPath: vaultPath)
        } catch {
            assertionFailure("UITest conflict fixture seeding failed: \(error)")
        }

        state.isSignedIn = false
        state.hasCompletedOnboarding = true
        state.hasSeenOnboarding = true
        state.gitHubUsername = ""
        state.gitHubDisplayName = ""
        state.gitHubAvatarURL = ""
        state.defaultAuthorName = "Sample Developer"
        state.defaultAuthorEmail = "developer@example.com"
        state.isDemoMode = false

        guard let headSHA else { return }
        let repo = RepoConfig(
            repoURL: UITestGitFixtures.conflictRemoteFileURL,
            branch: "main",
            authorName: "Sample Developer",
            authorEmail: "developer@example.com",
            vaultFolderName: UITestGitFixtures.conflictVaultFolderName,
            authMethod: .none,
            gitState: GitState(
                commitSHA: headSHA,
                treeSHA: "",
                branch: "main",
                blobSHAs: [:],
                lastSyncDate: Date().addingTimeInterval(-90)
            )
        )
        state.repos = [repo]
        state.syncStateByRepo = [repo.id: .diverged]
    }
}

// MARK: - Local libgit2 Fixture Builder

/// Builds the real on-disk git fixtures for the Issue #19 clone-flow and
/// conflict-resolver UI tests. Everything lives in the simulator's shared
/// temp area (`/tmp/syncmd-uitest-fixtures`), is rebuilt on every launch, and
/// involves no network, no credentials, and no pushes — the "remote" commits
/// are constructed directly in the local bare repository.
enum UITestGitFixtures {

    /// Simulator processes (app and UI-test runner) share the host `/tmp`, so
    /// a fixed absolute path is addressable from both sides.
    static var rootPath: String {
        // `-UITestFixtureInContainer`: keep the fixtures inside the app's own
        // container, for tests that need no script to reach them and for hosts
        // where the shared /tmp area belongs to another user.
        if ProcessInfo.processInfo.arguments.contains("-UITestFixtureInContainer") {
            return FileManager.default.temporaryDirectory.appendingPathComponent("syncmd-uitest-fixtures").path
        }
        #if targetEnvironment(simulator)
        // A leftover folder owned by another user (shared CI host) can't be
        // rebuilt, so fall back to the app's own container in that case.
        let shared = "/tmp/syncmd-uitest-fixtures"
        let fm = FileManager.default
        if fm.fileExists(atPath: shared), !fm.isWritableFile(atPath: shared) {
            return fm.temporaryDirectory.appendingPathComponent("syncmd-uitest-fixtures").path
        }
        return shared
        #else
        // Physical apps cannot write the simulator's host-shared /tmp path.
        return FileManager.default.temporaryDirectory.appendingPathComponent("syncmd-uitest-fixtures").path
        #endif
    }

    static var cloneBareRemotePath: String { rootPath + "/bare-remote.git" }
    static var conflictBareRemotePath: String { rootPath + "/conflict-fixture.git" }
    static var gitToolsBareRemotePath: String { rootPath + "/git-tools-fixture.git" }

    /// The `file://` URL the UI test types into AddRepoView's manual entry.
    static var cloneRemoteFileURL: String { "file://" + cloneBareRemotePath }
    static var conflictRemoteFileURL: String { "file://" + conflictBareRemotePath }

    /// Vault folder (inside the app's Documents) for the conflict working copy.
    static let conflictVaultFolderName = "conflict-fixture"

    static let conflictedPath = "notes/shared.md"

    static func conflictFiles(base: Bool, ours: Bool = false) -> [String: Data] {
        let shared: String
        if base {
            shared = "# Shared Notes\n\nBase version.\n"
        } else if ours {
            shared = "# Shared Notes\n\nOurs version — local commit.\n"
        } else {
            shared = "# Shared Notes\n\nTheirs version — remote commit.\n"
        }
        return [
            "README.md": Data("# Conflict Fixture\n\nDiverged local/remote fixture for the conflict resolver UI test.\n".utf8),
            conflictedPath: Data(shared.utf8),
        ]
    }

    // MARK: - Fixture Area

    static func resetFixtureArea() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: rootPath) {
            try fm.removeItem(atPath: rootPath)
        }
        try fm.createDirectory(atPath: rootPath, withIntermediateDirectories: true)
        clibgit2_init()
    }

    // MARK: - Bare Remote Construction

    /// Creates (or advances) a bare repository at `path`, committing `files`
    /// as a full-tree snapshot onto `refs/heads/<branch>` (default `main`) and
    /// pointing HEAD at main. A new branch starts from main's tip.
    @discardableResult
    static func commitToBare(
        atPath path: String,
        files: [String: Data],
        message: String,
        branch: String = "main"
    ) throws -> String {
        let branchRef = "refs/heads/\(branch)"
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try check(git_repository_init(&repo, path, 1), "init bare \(path)")
        }

        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        try check(git_repository_open(&repo, path), "open bare \(path)")

        let treeID = try buildTree(repo: repo, files: files)
        var tree: OpaquePointer?
        defer { if let tree { git_tree_free(tree) } }
        var treeIDCopy = treeID
        try check(git_tree_lookup(&tree, repo, &treeIDCopy), "lookup tree")

        var sig: UnsafeMutablePointer<git_signature>?
        defer { if let sig { git_signature_free(sig) } }
        try check(makeSignature(&sig), "signature")

        // Parent: the ref's current tip, when it exists.
        var parentCommit: OpaquePointer?
        defer { if let parentCommit { git_commit_free(parentCommit) } }
        var ref: OpaquePointer?
        defer { if let ref { git_reference_free(ref) } }
        var lookup = git_reference_lookup(&ref, repo, branchRef)
        if lookup != 0 {
            lookup = git_reference_lookup(&ref, repo, "refs/heads/main")
        }
        if lookup == 0, let target = git_reference_target(ref) {
            var targetCopy = target.pointee
            try check(git_commit_lookup(&parentCommit, repo, &targetCopy), "lookup parent")
        }

        var commitID = git_oid()
        if let parentCommit {
            var parents: [OpaquePointer?] = [parentCommit]
            try parents.withUnsafeMutableBufferPointer { buffer in
                try check(
                    git_commit_create(&commitID, repo, branchRef, sig, sig, nil, message, tree, 1, buffer.baseAddress),
                    "commit \(message)"
                )
            }
        } else {
            try check(
                git_commit_create(&commitID, repo, branchRef, sig, sig, nil, message, tree, 0, nil),
                "initial commit \(message)"
            )
        }

        // Point HEAD at main so clones default to the seeded branch.
        try check(git_repository_set_head(repo, "refs/heads/main"), "set HEAD")
        return hex(commitID)
    }

    // MARK: - Working Copy Construction

    /// Clones the bare repository into a fresh working copy at `path`.
    static func clone(fromBareAtPath barePath: String, toWorktreeAtPath path: String) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) {
            try fm.removeItem(atPath: path)
        }
        try fm.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )

        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        var opts = git_clone_options()
        git_clone_options_init(&opts, UInt32(GIT_CLONE_OPTIONS_VERSION))
        try check(git_clone(&repo, barePath, path, &opts), "clone \(barePath)")
    }

    /// Writes `files` into the working copy, stages, and commits on HEAD.
    @discardableResult
    static func commitWorktreeFiles(atPath path: String, files: [String: Data], message: String) throws -> String {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: path, isDirectory: true)
        for (relativePath, data) in files {
            let fileURL = root.appendingPathComponent(relativePath)
            try fm.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL)
        }

        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        try check(git_repository_open(&repo, path), "open worktree \(path)")

        var index: OpaquePointer?
        defer { if let index { git_index_free(index) } }
        try check(git_repository_index(&index, repo), "read index")
        for relativePath in files.keys {
            try check(git_index_add_bypath(index, relativePath), "stage \(relativePath)")
        }
        try check(git_index_write(index), "write index")

        var treeID = git_oid()
        try check(git_index_write_tree(&treeID, index), "write tree")
        var tree: OpaquePointer?
        defer { if let tree { git_tree_free(tree) } }
        try check(git_tree_lookup(&tree, repo, &treeID), "lookup tree")

        var headRef: OpaquePointer?
        defer { if let headRef { git_reference_free(headRef) } }
        try check(git_repository_head(&headRef, repo), "read HEAD")
        guard let headTarget = git_reference_target(headRef) else {
            throw NSError(
                domain: "UITestGitFixtures",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Working copy HEAD is unborn"]
            )
        }
        var parentCommit: OpaquePointer?
        defer { if let parentCommit { git_commit_free(parentCommit) } }
        var headCopy = headTarget.pointee
        try check(git_commit_lookup(&parentCommit, repo, &headCopy), "lookup HEAD commit")

        var sig: UnsafeMutablePointer<git_signature>?
        defer { if let sig { git_signature_free(sig) } }
        try check(makeSignature(&sig), "signature")

        var commitID = git_oid()
        var parents: [OpaquePointer?] = [parentCommit]
        try parents.withUnsafeMutableBufferPointer { buffer in
            try check(
                git_commit_create(&commitID, repo, "HEAD", sig, sig, nil, message, tree, 1, buffer.baseAddress),
                "worktree commit \(message)"
            )
        }
        return hex(commitID)
    }

    /// A second branch and a saved stash, leaving HEAD and the worktree clean.
    static func seedBranchAndStash(atPath path: String) throws {
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        try check(git_repository_open(&repo, path), "open Git Tools worktree")

        var head = git_oid()
        try check(git_reference_name_to_id(&head, repo, "HEAD"), "read HEAD")
        var branch: OpaquePointer?
        defer { if let branch { git_reference_free(branch) } }
        try check(git_reference_create(&branch, repo, "refs/heads/feature", &head, 0, nil), "create feature branch")

        try Data("# Git Tools Fixture\n\nSaved stash note.\n".utf8)
            .write(to: URL(fileURLWithPath: path).appendingPathComponent("README.md"))
        var signature: UnsafeMutablePointer<git_signature>?
        defer { if let signature { git_signature_free(signature) } }
        try check(makeSignature(&signature), "stash signature")
        var stashOID = git_oid()
        try check(git_stash_save(&stashOID, repo, signature, "Saved Git Tools note", 0), "save fixture stash")
    }

    /// Issue #111: points HEAD straight at its commit (detached), the state an
    /// interrupted rebase leaves behind. The clone's symbolic
    /// `refs/remotes/origin/HEAD` stays, which is what pull used to crash on.
    /// Issue #130: what Obsidian Git <= 2.41 left behind on mobile. The branch
    /// moves to origin/main, but the index and files keep the old commit.
    static func moveBranchToOriginWithoutCheckout(atPath path: String) throws {
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        try check(git_repository_open(&repo, path), "open stale-worktree fixture")
        var origin: OpaquePointer?
        defer { if let origin { git_reference_free(origin) } }
        try check(git_reference_lookup(&origin, repo, "refs/remotes/origin/main"), "lookup origin/main")
        guard let target = git_reference_target(origin) else {
            throw NSError(domain: "UITestGitFixtures", code: -1)
        }
        var moved: OpaquePointer?
        defer { if let moved { git_reference_free(moved) } }
        try check(git_reference_create(&moved, repo, "refs/heads/main", target, 1, nil), "move main without checkout")
    }

    static func detachHEAD(atPath path: String) throws {
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        try check(git_repository_open(&repo, path), "open detached-head fixture")
        try check(git_repository_detach_head(repo), "detach HEAD")
    }

    /// Both branches already name the same tree. Changing symbolic HEAD is an
    /// independent Git client operation and must not touch any worktree bytes.
    static func selectExistingFeatureHEAD(atPath path: String) throws {
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        try check(git_repository_open(&repo, path), "open external-branch fixture")
        try check(git_repository_set_head(repo, "refs/heads/feature"), "select external feature HEAD")
    }

    /// Fetches `origin` (local file transport — no credentials involved) so
    /// `refs/remotes/origin/main` reflects the advanced bare remote.
    static func fetchOrigin(atPath path: String) throws {
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        try check(git_repository_open(&repo, path), "open worktree \(path)")

        var remote: OpaquePointer?
        defer { if let remote { git_remote_free(remote) } }
        try check(git_remote_lookup(&remote, repo, "origin"), "lookup origin")

        var opts = git_fetch_options()
        git_fetch_options_init(&opts, UInt32(GIT_FETCH_OPTIONS_VERSION))
        try check(git_remote_fetch(remote, nil, &opts, nil), "fetch origin")
    }

    /// Gives origin a push address of its own.
    static func setPushURL(_ url: String, atPath path: String) throws {
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        try check(git_repository_open(&repo, path), "open \(path)")
        try check(git_remote_set_pushurl(repo, "origin", url), "set push address")
    }

    /// HEAD commit hex SHA of the repository at `path`.
    static func headHexSHA(atPath path: String) throws -> String {
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        try check(git_repository_open(&repo, path), "open \(path)")

        var headRef: OpaquePointer?
        defer { if let headRef { git_reference_free(headRef) } }
        try check(git_repository_head(&headRef, repo), "read HEAD")
        guard let target = git_reference_target(headRef) else {
            throw NSError(
                domain: "UITestGitFixtures",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "HEAD has no target"]
            )
        }
        return hex(target.pointee)
    }

    // MARK: - libgit2 Helpers

    private static func makeSignature(_ signature: inout UnsafeMutablePointer<git_signature>?) -> Int32 {
        if MarketingCapture.allowsFixtureStatusRefresh {
            // Fixed fixture commit IDs let device checks compare displayed HEAD
            // with the independently-created commit, not just a success label.
            return git_signature_new(&signature, "UITest Seeder", "uitest@syncmd.example", 1_700_000_000, 0)
        }
        return git_signature_now(&signature, "UITest Seeder", "uitest@syncmd.example")
    }

    private static func check(_ code: Int32, _ context: String) throws {
        guard code >= 0 else {
            throw NSError(
                domain: "UITestGitFixtures",
                code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "\(context) failed (libgit2 code \(code))"]
            )
        }
    }

    private static func hex(_ oid: git_oid) -> String {
        var copy = oid
        guard let cString = git_oid_tostr_s(&copy) else { return "" }
        return String(cString: cString)
    }

    /// Recursively builds a tree from `files` (full relative path → content).
    private static func buildTree(repo: OpaquePointer?, files: [String: Data]) throws -> git_oid {
        var builder: OpaquePointer?
        defer { if let builder { git_treebuilder_free(builder) } }
        try check(git_treebuilder_new(&builder, repo, nil), "treebuilder")

        var direct: [(name: String, data: Data)] = []
        var subdirectories: [String: [String: Data]] = [:]
        for (path, data) in files {
            let components = path.split(separator: "/").map(String.init)
            if components.count == 1 {
                direct.append((components[0], data))
            } else {
                let dir = components[0]
                let rest = components.dropFirst().joined(separator: "/")
                subdirectories[dir, default: [:]][rest] = data
            }
        }

        for (name, data) in direct {
            var blobID = git_oid()
            let written = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32 in
                git_blob_create_from_buffer(&blobID, repo, raw.baseAddress, raw.count)
            }
            try check(written, "blob \(name)")
            var id = blobID
            try check(
                git_treebuilder_insert(nil, builder, name, &id, GIT_FILEMODE_BLOB),
                "insert blob \(name)"
            )
        }

        for (dir, contents) in subdirectories {
            let subID = try buildTree(repo: repo, files: contents)
            var id = subID
            try check(
                git_treebuilder_insert(nil, builder, dir, &id, GIT_FILEMODE_TREE),
                "insert tree \(dir)"
            )
        }

        var treeID = git_oid()
        try check(git_treebuilder_write(&treeID, builder), "write tree")
        return treeID
    }
}

// MARK: - SSH host-key trust fixture (issue #324)

/// There is no SSH server on the simulator, so the clone below swaps only the
/// network handshake for a fixed, presented host key. The trust store check,
/// the thrown `sshHostKeyTrustRequired`, the prompt, the retry and the
/// settings screen are the real production code.
enum UITestSSHHostKeyFixture {
    static let host = "fixture-ssh.example.com"
    static let port = 22
    static let algorithm = "ssh-ed25519"
    static let fingerprint = "SHA256:FixtureHostKeyForUITestsOnly0000000000000"
    static let remoteURL = "ssh://git@fixture-ssh.example.com/team/notes.git"

    @MainActor static func seed(into state: AppState, mode: String) {
        if mode == "seed" {
            let store = GitLFSSSHHostKeyFileTrustStore.default
            for entry in store.userEntries() {
                try? store.removeTrust(host: entry.host, port: entry.port)
            }
            try? store.trust(algorithm: algorithm, fingerprint: fingerprint, host: host, port: port)
        }
        // A working copy cloned by an earlier run would read as a different
        // repository once the fixture remote is rebuilt below.
        try? FileManager.default.removeItem(
            at: AppState.appDocumentsDirectory.appendingPathComponent("ssh-trust-fixture", isDirectory: true)
        )
        try? UITestGitFixtures.resetFixtureArea()
        _ = try? UITestGitFixtures.commitToBare(
            atPath: UITestGitFixtures.cloneBareRemotePath,
            files: ["README.md": Data("# SSH trust fixture\n".utf8)],
            message: "Base commit for SSH trust UI test"
        )
        state.isSignedIn = false
        state.hasCompletedOnboarding = true
        state.hasSeenOnboarding = true
        state.gitHubUsername = ""
        state.gitHubDisplayName = ""
        state.gitHubAvatarURL = ""
        state.defaultAuthorName = "Sample Developer"
        state.defaultAuthorEmail = "developer@example.com"
        state.isDemoMode = false
        state.repos = [
            RepoConfig(
                repoURL: remoteURL,
                branch: "main",
                authorName: "Sample Developer",
                authorEmail: "developer@example.com",
                vaultFolderName: "ssh-trust-fixture",
                authMethod: .sshKey,
                authUsername: "git"
            )
        ]
    }

    /// Returns nil for any remote that is not the fixture host.
    static func cloneIfRequested(
        remoteURL: String,
        localURL: URL,
        branch: String?
    ) async throws -> LocalCloneResult? {
        guard MarketingCapture.sshHostKeyFixtureMode != nil,
              let remote = GitRemoteURL.parse(remoteURL), remote.isSSH,
              remote.host == host else { return nil }
        do {
            try GitLFSSSHHostKeyFileTrustStore.default.validate(
                algorithm: algorithm, fingerprint: fingerprint, host: host, port: remote.sshPort ?? port
            )
        } catch let error as GitLFSSSHHostKeyTrustError {
            throw LocalGitError.sshHostKeyTrustRequired(error)
        }
        return try await LocalGitService(localURL: localURL).clone(
            remoteURL: UITestGitFixtures.cloneRemoteFileURL,
            pat: GitRemoteCredentials.none.transportPayload,
            branch: branch
        )
    }
}
#endif
