#if DEBUG
import Foundation

/// Launch arguments for the "where do my notes go" e2e tests. Sample data
/// only; nothing personal and no network.
///
/// - `-UITestDestinationFixture first-run`: fresh first run that opens on the
///   save-location step.
/// - `-UITestDestinationFixture picker`: signed in (placeholder token), one
///   sample repository in the GitHub picker whose remote is a local bare
///   repository, no default save location.
/// - `-UITestPickFolder a,b,c`: answers each folder picker in turn from the
///   app's own container instead of showing the system picker. Names:
///   `vault` (a folder holding `.obsidian`), `obsidian` (a folder named
///   Obsidian), `clash` (holds a folder with the sample repo's name), `long`
///   (a very long folder name) and `cancel`.
/// - `-UITestVaultCheckAlways`: the GitHub picker opens the vault check
///   even when the app is unlocked, so the clone can run without a purchase.
enum UITestDestinationFixture {
    static let repoName = "fixture-notes"

    private static func value(for key: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: key), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static var mode: String? { value(for: "-UITestDestinationFixture") }
    static var isActive: Bool { mode != nil }
    static var alwaysShowsVaultCheck: Bool {
        ProcessInfo.processInfo.arguments.contains("-UITestVaultCheckAlways")
    }

    static var hasPickScript: Bool { value(for: "-UITestPickFolder") != nil }

    nonisolated(unsafe) private static var nextPickIndex = 0

    private static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("uitest-destination", isDirectory: true)
    }

    /// The next scripted answer, or `nil` for "cancel" (and when the script
    /// has run out).
    static func nextScriptedPick() -> URL? {
        let names = (value(for: "-UITestPickFolder") ?? "").split(separator: ",").map(String.init)
        defer { nextPickIndex += 1 }
        guard nextPickIndex < names.count else { return nil }
        let fm = FileManager.default
        func make(_ components: String...) -> URL {
            let url = components.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        switch names[nextPickIndex] {
        case "vault": return make("MyVault", ".obsidian").deletingLastPathComponent()
        case "obsidian": return make("Obsidian")
        case "clash":
            _ = make("Clash", repoName)
            return root.appendingPathComponent("Clash", isDirectory: true)
        case "long":
            return make("A-very-long-folder-name-for-checking-how-long-paths-wrap-at-the-largest-text-size")
        default: return nil
        }
    }

    /// Before AppState loads: a clean slate every launch.
    @MainActor
    static func prepareBeforeLaunch() {
        guard isActive else { return }
        Sync_mdApp.resetPersistedAuthAndReposForUITest()
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "defaultSaveLocationBookmark")
        defaults.removeObject(forKey: "appUnlock.reason")
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // A fresh simulator would show What's New over the screen under test.
        AppReleaseNotes.markCurrentVersionAsSeen(defaults: defaults)
        if mode == "picker" {
            defaults.set(true, forKey: "hasSeenOnboarding")
            defaults.set(true, forKey: "hasCompletedOnboarding")
        }
    }

    @MainActor
    static func seed(into state: AppState) {
        state.clearDefaultSaveLocation()
        // Sample identity, so the add-vault form is submittable without typing.
        state.defaultAuthorName = "Sample Developer"
        state.defaultAuthorEmail = "developer@example.com"
        guard mode == "picker" else { return }
        let remotePath = UITestGitFixtures.rootPath + "/\(repoName).git"
        do {
            try UITestGitFixtures.resetFixtureArea()
            try UITestGitFixtures.commitToBare(
                atPath: remotePath,
                files: ["README.md": Data("# Fixture notes\n\nSample vault for the destination e2e tests.\n".utf8)],
                message: "Base commit"
            )
        } catch {
            assertionFailure("UITest destination fixture seeding failed: \(error)")
        }
        state.isSignedIn = true
        state.hasCompletedOnboarding = true
        state.hasSeenOnboarding = true
        state.isDemoMode = false
        state.gitHubUsername = "sample-developer"
        let account = GitHubAccount(login: "sample-developer", displayName: "Sample Developer",
                                    avatarURL: "", email: "developer@example.com")
        state.gitHubAccounts = [account]
        state.activeGitHubAccountLogin = account.login
        state.pat = "fixture-placeholder-token"
        state.defaultAuthorName = "Sample Developer"
        state.defaultAuthorEmail = "developer@example.com"
        state.repos = []
        state.gitHubRepos = [GitHubRepo(
            id: 1, name: repoName, fullName: "sample-developer/\(repoName)", description: nil,
            isPrivate: false, htmlURL: "file://" + remotePath, defaultBranch: "main",
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            owner: GitHubRepo.Owner(login: "sample-developer"), size: 4, language: nil
        )]
    }
}
#endif
