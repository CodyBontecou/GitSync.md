import Foundation
import SwiftUI

struct GitHubAccount: Codable, Identifiable, Equatable {
    var id: String { login.lowercased() }

    let login: String
    var displayName: String
    var avatarURL: String
    var email: String
}

struct LFSAutoTrackingConfirmationRequest: Identifiable, Equatable {
    enum Action: Equatable {
        case stageFile(path: String, oldPath: String?)
        case stageAll
    }

    let id = UUID()
    let repoID: UUID
    let action: Action
    let candidates: [GitLFSAutoTrackingCandidate]

    var message: String {
        let listed = candidates.prefix(4).map { candidate in
            "• \(candidate.path) (\(ByteCountFormatter.string(fromByteCount: candidate.sizeBytes, countStyle: .file)))"
        }.joined(separator: "\n")
        let remaining = candidates.count > 4 ? "\n• +\(candidates.count - 4) more" : ""
        return String(localized: "These files look binary or large and are safer in Git LFS:\n\n\(listed)\(remaining)\n\nUse Git LFS? This will update and stage .gitattributes.")
    }
}

struct SSHHostKeyTrustRequest: Identifiable, Equatable {
    enum Operation: Equatable {
        case clone
        case pull
        case pushCurrentBranch
        case pushCommit(message: String)
        /// The clone already completed; only Git LFS hydration is blocked on
        /// the trust decision, so the retry re-runs hydration alone.
        case hydrateLFS
    }

    let id = UUID()
    let repoID: UUID
    let operation: Operation
    let trustError: GitLFSSSHHostKeyTrustError

    var title: String {
        switch trustError {
        case .unknownHostKey:
            return String(localized: "Trust SSH Host?")
        case .changedHostKey:
            return String(localized: "SSH Host Key Changed")
        }
    }

    var confirmButtonTitle: String {
        switch trustError {
        case .unknownHostKey:
            return String(localized: "Trust Host")
        case .changedHostKey:
            return String(localized: "Trust New Key")
        }
    }

    var message: String {
        switch trustError {
        case .unknownHostKey(let host, let port, let algorithm, let fingerprint, let sawOtherKeyTypes):
            let portString = String(port)
            if sawOtherKeyTypes {
                return String(localized: "\(host):\(portString) presented an SSH host key of a type not pinned before (\(algorithm)):\n\n\(fingerprint)\n\nThe git and Git LFS connections can negotiate different key types against the same server, so this is usually expected. Only trust it if this fingerprint matches your Forgejo/Git server.")
            }
            return String(localized: "\(host):\(portString) presented this SSH host key (\(algorithm)):\n\n\(fingerprint)\n\nOnly trust it if this fingerprint matches your Forgejo/Git server.")
        case .changedHostKey(let host, let port, let algorithm, let expectedFingerprint, let actualFingerprint):
            let portString = String(port)
            return String(localized: "\(host):\(portString) presented a different SSH host key for a previously pinned key type (\(algorithm)).\n\nPreviously trusted:\n\(expectedFingerprint)\n\nNew key:\n\(actualFingerprint)\n\nDo not trust the new key unless you intentionally rotated the server's SSH host key.")
        }
    }

    var host: String {
        switch trustError {
        case .unknownHostKey(let host, _, _, _, _), .changedHostKey(let host, _, _, _, _):
            return host
        }
    }

    var port: Int {
        switch trustError {
        case .unknownHostKey(_, let port, _, _, _), .changedHostKey(_, let port, _, _, _):
            return port
        }
    }

    var algorithm: String {
        switch trustError {
        case .unknownHostKey(_, _, let algorithm, _, _), .changedHostKey(_, _, let algorithm, _, _):
            return algorithm
        }
    }

    var fingerprintToTrust: String {
        switch trustError {
        case .unknownHostKey(_, _, _, let fingerprint, _):
            return fingerprint
        case .changedHostKey(_, _, _, _, let actualFingerprint):
            return actualFingerprint
        }
    }
}

private struct CommitMergeExecution: Sendable {
    let committedSHA: String?
    let mergeResult: MergeResult?
    let mergeConflicted: Bool
    let mergeErrorMessage: String?
    let pushErrorMessage: String?
}

private struct MergePushExecution: Sendable {
    let result: MergeResult
    let pushErrorMessage: String?
}

private struct FinalizeMergePushExecution: Sendable {
    let result: MergeFinalizeResult
    let headSHA: String
    let pushErrorMessage: String?
    /// True when the remote had moved and its new commits were merged in.
    let integratedRemote: Bool
    /// True when integrating the moved remote hit new conflicts.
    let hasNewConflicts: Bool
    let pushed: Bool
}

private struct RebasePullExecution: Sendable {
    let plan: PullPlan
    let result: LocalPullResult?
}

// MARK: - App State

@MainActor
@Observable
final class AppState {

    // MARK: - Repositories

    var repos: [RepoConfig] = [] {
        didSet {
            // Also covers persisted inventory reconciliation and replacement of
            // a working copy under the same ID, including remove/re-add.
            for old in oldValue {
                guard let current = repos.first(where: { $0.id == old.id }),
                      current.gitState.commitSHA == old.gitState.commitSHA,
                      current.vaultFolderName == old.vaultFolderName,
                      current.customVaultBookmarkData == old.customVaultBookmarkData,
                      current.customLocationIsParent == old.customLocationIsParent,
                      current.customVaultRelativePath == old.customVaultRelativePath else {
                    clearCommitHistoryCache(for: old.id)
                    continue
                }
            }
        }
    }
    var changeCounts: [UUID: Int] = [:]
    var statusEntriesByRepo: [UUID: [GitStatusEntry]] = [:]
    var syncStateByRepo: [UUID: RepoSyncState] = [:]
    var pullOutcomeByRepo: [UUID: PullOutcomeState] = [:]
    var diffByRepo: [UUID: UnifiedDiffResult] = [:]
    var branchesByRepo: [UUID: BranchInventory] = [:]
    var conflictSessionByRepo: [UUID: ConflictSession] = [:]
    var commitHistoryByRepo: [UUID: [GitCommitSummary]] = [:]
    var commitHistoryHasMoreByRepo: [UUID: Bool] = [:]
    var commitDetailByRepo: [UUID: [String: GitCommitDetail]] = [:]
    // Transient publication ownership only; never cancel shared Git actor work.
    @ObservationIgnored private var commitCacheEpochByRepo: [UUID: UUID] = [:]
    @ObservationIgnored private var historyRequestByRepo: [UUID: UUID] = [:]
    @ObservationIgnored private var historyDecorationRequestByRepo: [UUID: UUID] = [:]
    @ObservationIgnored private var detailRequestByRepo: [UUID: [String: UUID]] = [:]
    var stashesByRepo: [UUID: [GitStashEntry]] = [:]
    var tagsByRepo: [UUID: [GitTag]] = [:]

    // MARK: - Sync State

    var isSyncing: Bool = false
    var isRemovingGitTracking = false
    /// Shared across AppState instances used by the UI and App Intents.
    /// Clone must not remove a working folder while its metadata is backed up.
    private static var gitTrackingRemovalRoots = Set<String>()
    private static var detachedGitTrackingRoots = Set<String>()
    var syncingRepoID: UUID? = nil
    var syncProgress: String = ""

    /// In-flight Background Sync reconciliations per repository, refcounted
    /// so a cancelled flight unwinding late cannot hide a replacement
    /// flight's activity. Backs the transient Background Sync banner so
    /// foreground Git work is visible instead of experienced as unexplained lag.
    var backgroundSyncFlightCounts: [UUID: Int] = [:]
    var isBackgroundSyncing: Bool { backgroundSyncFlightCounts.values.contains { $0 > 0 } }
    var backgroundSyncRepoCount: Int { backgroundSyncFlightCounts.values.filter { $0 > 0 }.count }

    // MARK: - OAuth / Auth

    var isSignedIn: Bool = false
    var gitHubUsername: String = ""
    var gitHubDisplayName: String = ""
    var gitHubAvatarURL: String = ""
    var defaultAuthorName: String = ""
    var defaultAuthorEmail: String = ""
    var gitHubRepos: [GitHubRepo] = []
    var isLoadingRepos: Bool = false
    var gitHubAccounts: [GitHubAccount] = []
    var activeGitHubAccountLogin: String = ""

    // MARK: - Callback State (x-callback-url from Obsidian or Shortcuts)

    /// When set, the UI programmatically navigates to this repo's VaultView.
    var callbackNavigateToRepoID: UUID? = nil

    /// Result from a completed callback operation — shown briefly before redirecting.
    var callbackResult: CallbackResultState? = nil

    // MARK: - Default Save Location

    var defaultSaveLocationBookmarkData: Data? = nil
    var resolvedDefaultSaveURL: URL? = nil
    private var defaultSaveAccessingScope: Bool = false

    /// Whether onboarding (including the save-location step) has been completed.
    var hasCompletedOnboarding: Bool = false

    /// Whether the user has seen the feature onboarding slides.
    var hasSeenOnboarding: Bool = false

    // MARK: - Demo Mode

    var isDemoMode: Bool = false

    // MARK: - Review Prompt

    /// Counted syncs and prompt history (see `ReviewPromptPolicy`).
    @ObservationIgnored var reviewPromptPolicy = ReviewPromptPolicy()
    /// A good moment for the rating prompt, waiting for the screen to be
    /// clear. `ContentView` watches `reviewPromptRequestID` and presents it.
    var pendingReviewMoment: ReviewPromptMoment? = nil
    var reviewPromptRequestID: Int = 0

    // MARK: - Errors & Confirmations

    var lastError: String? = nil
    var showError: Bool = false
    /// Visible modal hosts, ordered from the vault to the topmost sheet.
    var errorAlertPresenters: [UUID] = []
    var pendingLFSAutoTrackingConfirmation: LFSAutoTrackingConfirmationRequest? = nil
    /// "Download missing contents" runs, by vault. They outlive the screen.
    var lfsDownloads: [UUID: LFSMissingDownload] = [:]
    var pendingSSHHostKeyTrustRequest: SSHHostKeyTrustRequest? = nil
    /// Visible modal hosts of the SSH host-key trust prompt, topmost last.
    var sshHostKeyTrustPresenters: [UUID] = []

    // MARK: - Security-Scoped URLs (runtime only)

    private var resolvedCustomURLs: [UUID: URL] = [:]
    private var accessingSecurityScope: Set<UUID> = []
    var vaultAccessErrors: [UUID: VaultAccessError] = [:]

    enum VaultAccessError: LocalizedError, Equatable {
        case unresolvedBookmark, deniedScope, unavailableFolder, wrongFolder, persistenceFailed

        var errorDescription: String? {
            switch self {
            case .unresolvedBookmark, .deniedScope, .unavailableFolder:
                String(localized: "Folder access is unavailable. Reauthorize the original folder in Repository Settings. Your files and repository settings have been preserved.")
            case .wrongFolder:
                String(localized: "Select the original folder containing this repository. No files or settings were changed.")
            case .persistenceFailed:
                String(localized: "Could not save folder access. No files were changed.")
            }
        }
    }

    /// Injectable OS boundary; production uses Foundation bookmark and scope APIs.
    struct VaultBookmarkAccess {
        var resolve: (Data) throws -> (url: URL, isStale: Bool) = { data in
            var stale = false
            let url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            return (url, stale)
        }
        var start: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
        var stop: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
        var create: (URL) throws -> Data = { try $0.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) }
    }

    private let vaultBookmarkAccess: VaultBookmarkAccess

    // MARK: - Background Status Refresh

    private var changeDetectionInFlight: Set<UUID> = []
    private var pendingChangeDetection: Set<UUID> = []
    private var lastChangeDetectionStartedAt: [UUID: Date] = [:]
    private var repoMutationGeneration: [UUID: Int] = [:]
    private var didScheduleInitialChangeDetection = false

    // MARK: - PAT / GitHub Accounts

    var pat: String {
        get {
            if let token = gitHubToken(for: activeGitHubAccountLogin), !token.isEmpty {
                return token
            }
            return KeychainService.load(key: "github_pat") ?? ""
        }
        set {
            if newValue.isEmpty {
                if !activeGitHubAccountLogin.isEmpty {
                    KeychainService.delete(key: Self.gitHubTokenKey(for: activeGitHubAccountLogin))
                }
                KeychainService.delete(key: "github_pat")
            } else if !activeGitHubAccountLogin.isEmpty {
                KeychainService.save(key: Self.gitHubTokenKey(for: activeGitHubAccountLogin), value: newValue)
            } else {
                KeychainService.save(key: "github_pat", value: newValue)
            }
        }
    }

    var activeGitHubAccount: GitHubAccount? {
        gitHubAccounts.first { $0.login.caseInsensitiveCompare(activeGitHubAccountLogin) == .orderedSame }
    }

    var visibleRepos: [RepoConfig] {
        repos.filter { shouldShowRepoForActiveAccount($0) }
    }

    private static func gitHubTokenKey(for login: String) -> String {
        "github_pat_\(login.lowercased())"
    }

    func gitHubToken(for login: String?) -> String? {
        guard let login = login?.trimmingCharacters(in: .whitespacesAndNewlines), !login.isEmpty else { return nil }
        return KeychainService.load(key: Self.gitHubTokenKey(for: login))
    }

    private func shouldShowRepoForActiveAccount(_ repo: RepoConfig) -> Bool {
        if isDemoMode { return true }
        if let ownerLogin = repo.gitHubAccountLogin?.trimmingCharacters(in: .whitespacesAndNewlines), !ownerLogin.isEmpty {
            return isSignedIn && ownerLogin.caseInsensitiveCompare(activeGitHubAccountLogin) == .orderedSame
        }
        if repo.authMethod == .gitHubPAT, GitRemoteURL.parse(repo.repoURL)?.isGitHub == true {
            return isSignedIn
        }
        return true
    }

    // MARK: - Per-Repo Remote Credentials

    private static func repoCredentialKey(_ repoID: UUID, _ suffix: String) -> String {
        "repo_\(repoID.uuidString)_\(suffix)"
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        values
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    func saveRemoteCredentials(_ credentials: GitRemoteCredentials, for repoID: UUID) {
        clearRemoteCredentials(for: repoID)

        let username = credentials.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !username.isEmpty {
            KeychainService.save(key: Self.repoCredentialKey(repoID, "username"), value: username)
        }
        if !credentials.password.isEmpty {
            KeychainService.save(key: Self.repoCredentialKey(repoID, "password"), value: credentials.password)
        }
        if !credentials.privateKey.isEmpty {
            KeychainService.save(key: Self.repoCredentialKey(repoID, "ssh_private_key"), value: credentials.privateKey)
        }
        if !credentials.publicKey.isEmpty {
            KeychainService.save(key: Self.repoCredentialKey(repoID, "ssh_public_key"), value: credentials.publicKey)
        }
        if !credentials.passphrase.isEmpty {
            KeychainService.save(key: Self.repoCredentialKey(repoID, "ssh_passphrase"), value: credentials.passphrase)
        }
    }

    func clearRemoteCredentials(for repoID: UUID) {
        KeychainService.delete(key: Self.repoCredentialKey(repoID, "username"))
        KeychainService.delete(key: Self.repoCredentialKey(repoID, "password"))
        KeychainService.delete(key: Self.repoCredentialKey(repoID, "ssh_private_key"))
        KeychainService.delete(key: Self.repoCredentialKey(repoID, "ssh_public_key"))
        KeychainService.delete(key: Self.repoCredentialKey(repoID, "ssh_passphrase"))
    }

    /// Bound to the saved repository address; see `GitRemoteCredentials.savedRemoteURL`.
    func remoteCredentials(for repo: RepoConfig) -> GitRemoteCredentials {
        var credentials = unscopedRemoteCredentials(for: repo).scoped(to: repo.repoURL)
        credentials.approvedPushEndpoint = GitPushServerApprovalStore.shared.approvedEndpoint(repoID: repo.id)
        return credentials
    }

    private func unscopedRemoteCredentials(for repo: RepoConfig) -> GitRemoteCredentials {
        switch repo.authMethod {
        case .gitHubPAT:
            let token = gitHubToken(for: repo.gitHubAccountLogin) ?? pat
            return token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .none : .gitHubPAT(token)
        case .none:
            return .none
        case .httpsToken:
            let username = Self.firstNonEmpty(
                KeychainService.load(key: Self.repoCredentialKey(repo.id, "username")),
                repo.authUsername,
                GitRemoteURL.parse(repo.repoURL)?.username
            ) ?? ""
            let password = KeychainService.load(key: Self.repoCredentialKey(repo.id, "password")) ?? ""
            return .httpsToken(username: username, password: password)
        case .sshKey:
            let username = Self.firstNonEmpty(
                KeychainService.load(key: Self.repoCredentialKey(repo.id, "username")),
                repo.authUsername,
                GitRemoteURL.parse(repo.repoURL)?.username
            ) ?? "git"
            return .sshKey(
                username: username,
                privateKey: KeychainService.load(key: Self.repoCredentialKey(repo.id, "ssh_private_key")) ?? "",
                publicKey: KeychainService.load(key: Self.repoCredentialKey(repo.id, "ssh_public_key")) ?? "",
                passphrase: KeychainService.load(key: Self.repoCredentialKey(repo.id, "ssh_passphrase")) ?? ""
            )
        }
    }

    func authPayload(for repo: RepoConfig) -> String {
        remoteCredentials(for: repo).transportPayload
    }

    // MARK: - Home & Vault insights

    /// When change detection last completed for any vault ("checked 2 min ago").
    var lastStatusCheckDate: Date? = nil
    /// Fetch time, LFS size and upstream ahead/behind per vault.
    var vaultMetaByRepo: [UUID: VaultRepositoryMeta] = [:]
    /// When `vaultMetaByRepo[id].lfsBytes` was last measured (it walks a directory).
    var vaultLFSMeasuredAt: [UUID: Date] = [:]
    /// `+added / −deleted` per changed path (NFC keys) for the Changes tab.
    var workingLineStatsByRepo: [UUID: [String: GitLineStats]] = [:]
    /// Commit OID → branch/tag labels for the History rail.
    var commitRefLabelsByRepo: [UUID: [String: [GitRefLabel]]] = [:]
    /// Commit OID → parent and file counts for the History rail.
    var commitExtrasByRepo: [UUID: [String: GitCommitExtras]] = [:]
    /// Home "Sync all" run in progress.
    var isSyncingAllVaults = false
    var syncAllProgressText: String? = nil

    // MARK: - Sync States (progress, sign-in, rejection, offline, feedback)
    // Behavior lives in AppState+SyncStates.swift.

    /// Structured progress of the foreground push/pull/sync/clone.
    var syncActivity: SyncActivity? = nil
    /// GitHub-token vaults whose last sync failed authentication.
    var authExpiredRepoIDs: Set<UUID> = []
    var authExpiredAt: Date? = nil
    /// Non-fast-forward push rejections awaiting a decision, per vault.
    var pushRejectionByRepo: [UUID: PushRejectionState] = [:]
    var isOffline: Bool = false
    var lastOnlineAt: Date? = nil
    /// Vaults that tried to sync while offline; replayed when back online.
    var offlineQueue: [UUID: OfflineQueuedOperation] = [:]
    var currentToast: TideToastItem? = nil
    /// Last fetch outcome per vault, shown inline in the Git sheet (whose
    /// presentation covers the root toast host).
    var fetchResultByRepo: [UUID: TideToastItem] = [:]
    /// A lingering `index.lock` per vault (issue #66), surfaced with a
    /// confirmed "Remove Lock" action instead of forcing a re-clone.
    var indexLockByRepo: [UUID: GitIndexLockStatus] = [:]
    /// Background runs since the app was last in the foreground.
    var backgroundRunSummary: BackgroundRunSummary? = nil
    /// Vaults whose Background Sync stopped and need the user (merge etc.).
    var backgroundStoppedRepoIDs: [UUID] = []
    var backgroundStopReasons: [UUID: RepoAssistAttention] = [:]
    /// Set to open a vault from Home banners, toasts and state rows.
    var vaultNavigationRequest: UUID? = nil
    /// An Obsidian connection request waiting for the user's approval. Credentials
    /// are exported only after `approvePendingObsidianConnection()`.
    struct PendingObsidianConnection: Equatable {
        let url: URL
        let repoName: String
        let vaultName: String
    }
    var pendingObsidianConnection: PendingObsidianConnection? = nil
    #if DEBUG
    /// UI-test evidence only: the last callback status sent to Obsidian.
    var obsidianCallbackDebugStatus = "none"
    #endif
    @ObservationIgnored var syncStateRuntime = SyncStateRuntime()

    // MARK: - Dependencies

    private let gitRepositoryFactory: (URL) -> any GitRepositoryProtocol
    /// Repositories whose clone is running; background status checks skip them.
    private(set) var cloneInFlightRepoIDs: Set<UUID> = []
    private let obsidianCredentialHandoff = ObsidianCredentialHandoff()
    private let sshHostKeyTrustStore: any GitLFSSSHHostKeyTrustStore
    private let repoPersistenceStore: RepoPersistenceStore
    private let persistedReposURL: URL
    // Deterministic scheduling seam for tests. Production leaves this nil:
    // hold a completed read AFTER its shared Git lease has been released,
    // but BEFORE AppState can publish either its value or its error.
    private let commitCachePublicationHook: (@MainActor @Sendable (UUID, String?) async -> Void)?
    private let gitTrackingRemovalService: GitTrackingRemovalService
    let folderPublication: FolderPublicationCoordinator
    private var persistedRepoSnapshot: [UUID: RepoConfig] = [:]
    var assistConfigurationChangeHandler: (@MainActor @Sendable () -> Void)?
    var assistInventoryChangeHandler: (@MainActor @Sendable () -> Void)?
    var assistRepositoryRemovalHandler: (@MainActor @Sendable (RepoConfig) -> Void)?

    // MARK: - Init

    init(
        gitRepositoryFactory: @escaping (URL) -> any GitRepositoryProtocol = { LocalGitService(localURL: $0) },
        sshHostKeyTrustStore: any GitLFSSSHHostKeyTrustStore = GitLFSSSHHostKeyFileTrustStore.default,
        repoPersistenceStore: RepoPersistenceStore = .shared,
        reposFileURL: URL? = nil,
        loadPersistedState: Bool = true,
        vaultBookmarkAccess: VaultBookmarkAccess = VaultBookmarkAccess(),
        folderPublicationCoordinator: FolderPublicationCoordinator? = nil,
        gitTrackingRemovalService: GitTrackingRemovalService = GitTrackingRemovalService(),
        commitCachePublicationHook: (@MainActor @Sendable (UUID, String?) async -> Void)? = nil
    ) {
        self.gitRepositoryFactory = { url in
            SerializedGitRepository(base: gitRepositoryFactory(url), localURL: url)
        }
        self.vaultBookmarkAccess = vaultBookmarkAccess
        self.sshHostKeyTrustStore = sshHostKeyTrustStore
        self.repoPersistenceStore = repoPersistenceStore
        self.persistedReposURL = reposFileURL ?? Self.reposFileURL
        self.commitCachePublicationHook = commitCachePublicationHook
        self.gitTrackingRemovalService = gitTrackingRemovalService
        let publicationStoreURL: URL
        if let reposFileURL {
            publicationStoreURL = reposFileURL.deletingLastPathComponent().appendingPathComponent("folder-publications.json")
        } else if loadPersistedState {
            publicationStoreURL = FolderPublicationStore.defaultURL
        } else {
            publicationStoreURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("folder-publication-tests-\(UUID().uuidString)/progress.json")
        }
        self.folderPublication = folderPublicationCoordinator
            ?? FolderPublicationCoordinator(store: FolderPublicationStore(url: publicationStoreURL))
        if loadPersistedState {
            loadState()
            migrateKnownGitCredentialAccessibilityIfNeeded()
        }
    }

    // MARK: - Persistence

    /// The app's own Documents directory — the root of GitSync.md-managed
    /// storage and the anchor for rediscovered in-container repositories.
    nonisolated static var appDocumentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    /// Stable filesystem identity for path comparisons. FileManager may return
    /// descendants with symlinked ancestors resolved (notably `/var` as
    /// `/private/var` on iOS), even when the root URL keeps the unresolved form.
    nonisolated static func canonicalFilePath(for url: URL) -> String {
        VaultFolderName.canonicalPath(url)
    }

    nonisolated static var persistedReposFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("SyncMD", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("repos.json")
    }

    nonisolated private static var reposFileURL: URL {
        persistedReposFileURL
    }

    nonisolated static func loadPersistedRepos() -> [RepoConfig] {
        RepoPersistenceStore.shared.load(from: persistedReposFileURL)
    }

    private func loadState() {
        let defaults = UserDefaults.standard
        gitHubUsername = defaults.string(forKey: "gitHubUsername") ?? ""
        gitHubDisplayName = defaults.string(forKey: "gitHubDisplayName") ?? ""
        gitHubAvatarURL = defaults.string(forKey: "gitHubAvatarURL") ?? ""
        defaultAuthorName = defaults.string(forKey: "authorName") ?? ""
        defaultAuthorEmail = defaults.string(forKey: "authorEmail") ?? ""
        hasCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")
        hasSeenOnboarding = defaults.bool(forKey: "hasSeenOnboarding")
        reviewPromptPolicy.migrateLegacyKeyIfNeeded()

        if let accountData = defaults.data(forKey: "gitHubAccounts"),
           let decodedAccounts = try? JSONDecoder().decode([GitHubAccount].self, from: accountData) {
            gitHubAccounts = decodedAccounts
        }
        activeGitHubAccountLogin = defaults.string(forKey: "activeGitHubAccountLogin") ?? ""
        migrateLegacyGitHubAccountIfNeeded()
        restoreActiveGitHubAccount()

        // Load default save location bookmark
        defaultSaveLocationBookmarkData = defaults.data(forKey: "defaultSaveLocationBookmark")
        resolveDefaultSaveBookmark()

        // Try to load multi-repo state
        let persistedRepos: [RepoConfig]
        do {
            persistedRepos = try repoPersistenceStore.loadStrict(from: persistedReposURL)
        } catch {
            persistedRepos = []
            DebugLogger.shared.error("persistence", "Could not load repository settings", detail: error.localizedDescription)
            lastError = error.localizedDescription
            showError = true
        }
        if !persistedRepos.isEmpty || FileManager.default.fileExists(atPath: persistedReposURL.path) {
            repos = persistedRepos
            persistedRepoSnapshot = Dictionary(uniqueKeysWithValues: persistedRepos.map { ($0.id, $0) })
        } else {
            // Migration from single-repo state
            migrateFromLegacy()
        }

        migrateRepoAccountOwnershipIfNeeded()

        // Resolve custom vault bookmarks
        for repo in repos {
            resolveVaultBookmark(for: repo.id)
        }

        // Validate that cloned repos still exist on disk
        validateClonedRepos()

        // Do not scan Git status synchronously during app construction. Large
        // vaults (especially hydrated Git LFS files) can make launch appear as
        // a black screen or trigger iOS watchdog kills. The first refresh is
        // scheduled after the initial UI frame in ContentView.onAppear.
    }

    private func migrateFromLegacy() {
        let defaults = UserDefaults.standard
        let legacyRepoURL = defaults.string(forKey: "repoURL") ?? ""
        let legacyIsSetUp = defaults.bool(forKey: "isSetUp")

        guard legacyIsSetUp, !legacyRepoURL.isEmpty else { return }

        let legacyGitState = GitState.loadLegacy() ?? .empty

        let config = RepoConfig(
            repoURL: legacyRepoURL,
            branch: defaults.string(forKey: "branch") ?? "main",
            authorName: defaults.string(forKey: "authorName") ?? "",
            authorEmail: defaults.string(forKey: "authorEmail") ?? "",
            vaultFolderName: defaults.string(forKey: "vaultFolderName") ?? "vault",
            customVaultBookmarkData: defaults.data(forKey: "vaultBookmark"),
            gitHubAccountLogin: activeGitHubAccountLogin.isEmpty ? nil : activeGitHubAccountLogin,
            gitState: legacyGitState
        )

        repos = [config]
        saveRepos()

        // Clean up legacy keys
        GitState.deleteLegacy()
        defaults.removeObject(forKey: "isSetUp")
        defaults.removeObject(forKey: "repoURL")
        defaults.removeObject(forKey: "branch")
        defaults.removeObject(forKey: "vaultFolderName")
        defaults.removeObject(forKey: "vaultBookmark")
    }

    private func migrateLegacyGitHubAccountIfNeeded() {
        guard gitHubAccounts.isEmpty,
              let legacyToken = KeychainService.load(key: "github_pat"),
              !legacyToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !gitHubUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        let account = GitHubAccount(
            login: gitHubUsername,
            displayName: gitHubDisplayName.isEmpty ? gitHubUsername : gitHubDisplayName,
            avatarURL: gitHubAvatarURL,
            email: defaultAuthorEmail
        )
        gitHubAccounts = [account]
        activeGitHubAccountLogin = account.login
        KeychainService.save(key: Self.gitHubTokenKey(for: account.login), value: legacyToken)
    }

    private func restoreActiveGitHubAccount() {
        if activeGitHubAccountLogin.isEmpty || gitHubToken(for: activeGitHubAccountLogin)?.isEmpty != false {
            activeGitHubAccountLogin = gitHubAccounts.first(where: { gitHubToken(for: $0.login)?.isEmpty == false })?.login ?? ""
        }

        guard let account = activeGitHubAccount,
              gitHubToken(for: account.login)?.isEmpty == false
        else {
            isSignedIn = false
            activeGitHubAccountLogin = ""
            gitHubRepos = []
            return
        }

        isSignedIn = true
        applyGitHubAccount(account)
    }

    private func migrateRepoAccountOwnershipIfNeeded() {
        guard !activeGitHubAccountLogin.isEmpty else { return }
        var didChange = false
        for idx in repos.indices {
            guard repos[idx].gitHubAccountLogin?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
                  repos[idx].authMethod == .gitHubPAT,
                  GitRemoteURL.parse(repos[idx].repoURL)?.isGitHub == true
            else { continue }
            repos[idx].gitHubAccountLogin = activeGitHubAccountLogin
            didChange = true
        }
        if didChange { saveRepos() }
    }

    private func applyGitHubAccount(_ account: GitHubAccount) {
        gitHubUsername = account.login
        gitHubDisplayName = account.displayName
        gitHubAvatarURL = account.avatarURL
        defaultAuthorName = account.displayName.isEmpty ? account.login : account.displayName
        defaultAuthorEmail = account.email
    }

    @discardableResult
    func saveRepos(replaceAll: Bool = false) -> Bool {
        let current = Dictionary(uniqueKeysWithValues: repos.map { ($0.id, $0) })
        do {
            let persisted: [RepoConfig]
            if replaceAll {
                try repoPersistenceStore.replaceAll(repos, at: persistedReposURL)
                persisted = repos
            } else {
                var changes: [RepoPersistenceStore.Change] = []
                for repo in repos {
                    if let original = persistedRepoSnapshot[repo.id] {
                        if original != repo { changes.append(.update(original: original, modified: repo)) }
                    } else {
                        changes.append(.add(repo))
                    }
                }
                for original in persistedRepoSnapshot.values where current[original.id] == nil {
                    changes.append(.remove(original: original))
                }
                guard !changes.isEmpty else { return true }
                persisted = try repoPersistenceStore.apply(changes, to: persistedReposURL)
            }

            // `apply` may have merged fields or records written by another
            // AppState. Reconcile those values without changing the ordering of
            // repositories already visible in this instance; then append records
            // discovered concurrently. Keeping every persisted record locally is
            // important because a later save interprets a missing snapshot ID as
            // an intentional deletion.
            let persistedByID = Dictionary(uniqueKeysWithValues: persisted.map { ($0.id, $0) })
            let localIDs = Set(repos.map(\.id))
            repos = repos.compactMap { persistedByID[$0.id] }
                + persisted.filter { !localIDs.contains($0.id) }
            persistedRepoSnapshot = persistedByID
            return true
        } catch {
            DebugLogger.shared.error("persistence", "Could not save repository settings", detail: error.localizedDescription)
            lastError = error.localizedDescription
            showError = true
            return false
        }
    }

    func serializedRepository(repoID: UUID) throws -> SerializedGitRepository {
        let url = try requireVaultURL(for: repoID)
        guard repoIndex(id: repoID) != nil,
              let repository = gitRepositoryFactory(url) as? SerializedGitRepository else {
            throw LocalGitError.notCloned
        }
        return repository
    }

    private func migrateKnownGitCredentialAccessibilityIfNeeded() {
        var keys = ["github_pat"]
        keys.append(contentsOf: gitHubAccounts.map { Self.gitHubTokenKey(for: $0.login) })
        for repo in repos {
            keys.append(contentsOf: [
                Self.repoCredentialKey(repo.id, "username"),
                Self.repoCredentialKey(repo.id, "password"),
                Self.repoCredentialKey(repo.id, "ssh_private_key"),
                Self.repoCredentialKey(repo.id, "ssh_public_key"),
                Self.repoCredentialKey(repo.id, "ssh_passphrase")
            ])
        }
        KeychainService.migrateKnownGitCredentialsIfNeeded(keys: keys)
    }

    func saveGlobalSettings() {
        let defaults = UserDefaults.standard
        defaults.set(gitHubUsername, forKey: "gitHubUsername")
        defaults.set(gitHubDisplayName, forKey: "gitHubDisplayName")
        defaults.set(gitHubAvatarURL, forKey: "gitHubAvatarURL")
        defaults.set(defaultAuthorName, forKey: "authorName")
        defaults.set(defaultAuthorEmail, forKey: "authorEmail")
        defaults.set(hasCompletedOnboarding, forKey: "hasCompletedOnboarding")
        defaults.set(hasSeenOnboarding, forKey: "hasSeenOnboarding")
        defaults.set(activeGitHubAccountLogin, forKey: "activeGitHubAccountLogin")
        if let accountData = try? JSONEncoder().encode(gitHubAccounts) {
            defaults.set(accountData, forKey: "gitHubAccounts")
        }

        if let bookmarkData = defaultSaveLocationBookmarkData {
            defaults.set(bookmarkData, forKey: "defaultSaveLocationBookmark")
        } else {
            defaults.removeObject(forKey: "defaultSaveLocationBookmark")
        }
    }

    // MARK: - Default Save Location

    func setDefaultSaveLocation(_ url: URL) {
        clearDefaultSaveLocation()

        guard url.startAccessingSecurityScopedResource() else { return }

        guard let bookmark = try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) else {
            url.stopAccessingSecurityScopedResource()
            return
        }

        defaultSaveLocationBookmarkData = bookmark
        resolvedDefaultSaveURL = url
        defaultSaveAccessingScope = true
        saveGlobalSettings()
    }

    func clearDefaultSaveLocation() {
        if defaultSaveAccessingScope, let url = resolvedDefaultSaveURL {
            url.stopAccessingSecurityScopedResource()
            defaultSaveAccessingScope = false
        }
        resolvedDefaultSaveURL = nil
        defaultSaveLocationBookmarkData = nil
        saveGlobalSettings()
    }

    var defaultSaveDisplayPath: String {
        resolvedDefaultSaveURL?.path ?? ""
    }

    var hasDefaultSaveLocation: Bool {
        resolvedDefaultSaveURL != nil
    }

    private func resolveDefaultSaveBookmark() {
        guard let bookmarkData = defaultSaveLocationBookmarkData else { return }

        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return }

        if url.startAccessingSecurityScopedResource() {
            defaultSaveAccessingScope = true
        }
        resolvedDefaultSaveURL = url

        if isStale {
            if let newBookmark = try? url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                defaultSaveLocationBookmarkData = newBookmark
                saveGlobalSettings()
            }
        }
    }

    // MARK: - Repo Access

    func repo(id: UUID) -> RepoConfig? {
        repos.first { $0.id == id }
    }

    func repoIndex(id: UUID) -> Int? {
        repos.firstIndex { $0.id == id }
    }

    func hasLocalRepositoryAccess(repoID: UUID) -> Bool {
        guard let repo = repo(id: repoID), vaultAccessErrors[repoID] == nil else { return false }
        guard repo.customVaultBookmarkData != nil else { return true }
        guard let url = resolvedCustomURLs[repoID] else { return false }
        let homePath = Self.canonicalFilePath(for: URL(fileURLWithPath: NSHomeDirectory()))
        return accessingSecurityScope.contains(repoID)
            || Self.canonicalFilePath(for: url).hasPrefix(homePath + "/")
    }

    /// Nil is intentional: an external bookmark must never fall back to Documents.
    func vaultURL(for repoID: UUID) -> URL? {
        guard let repo = repo(id: repoID), vaultAccessErrors[repoID] == nil else { return nil }
        if let customURL = resolvedCustomURLs[repoID] {
            return workingCopyURL(root: customURL, repo: repo)
        }
        guard repo.customVaultBookmarkData == nil else { return nil }
        if let relativePath = repo.customVaultRelativePath {
            // Rediscovered working copy inside the app's own container,
            // possibly nested below Documents.
            return Self.appDocumentsDirectory.appendingPathComponent(relativePath, isDirectory: true)
        }
        return repo.defaultVaultURL
    }

    func requireVaultURL(for repoID: UUID) throws -> URL {
        guard let url = vaultURL(for: repoID) else {
            throw vaultAccessErrors[repoID] ?? VaultAccessError.unavailableFolder
        }
        return url
    }

    /// Nonthrowing UI operations stop before constructing a repository or touching files.
    func vaultURLForOperation(for repoID: UUID) -> URL? {
        do { return try requireVaultURL(for: repoID) }
        catch { showError(error); return nil }
    }

    func vaultDisplayPath(for repoID: UUID) -> String {
        if let customURL = resolvedCustomURLs[repoID] {
            if let repo = repo(id: repoID), let relativePath = repo.customVaultRelativePath,
               !relativePath.isEmpty {
                return customURL.appendingPathComponent(relativePath).path
            }
            if let repo = repo(id: repoID), repo.customLocationIsParent {
                return customURL.appendingPathComponent(repo.vaultFolderName).path
            }
            return customURL.path
        }
        guard let repo = repo(id: repoID) else { return "" }
        if repo.customVaultBookmarkData != nil {
            return String(localized: "External folder — reauthorization required")
        }
        if let relativePath = repo.customVaultRelativePath {
            return String(localized: "On My iPhone › GitSync.md › \(relativePath)").forThisDevice
        }
        return String(localized: "On My iPhone › GitSync.md › \(repo.vaultFolderName)").forThisDevice
    }

    func isUsingCustomLocation(for repoID: UUID) -> Bool {
        repo(id: repoID)?.customVaultBookmarkData != nil
    }

    // MARK: - Vault Location

    /// Re-select the original grant root, not a destination for a move/clone.
    /// Parent and relative-path semantics, Git state and all local files stay intact.
    func reauthorizeVaultLocation(_ url: URL, for repoID: UUID) throws {
        guard let idx = repoIndex(id: repoID), repos[idx].customVaultBookmarkData != nil else {
            throw VaultAccessError.wrongFolder
        }
        guard vaultBookmarkAccess.start(url) else { throw VaultAccessError.deniedScope }
        var adopted = false
        defer { if !adopted { vaultBookmarkAccess.stop(url) } }
        let original = repos[idx]
        let target = workingCopyURL(root: url, repo: original)
        let contents = try FileManager.default.contentsOfDirectory(atPath: target.path)
        guard contents.contains(".git"), target.lastPathComponent == original.vaultFolderName else {
            throw VaultAccessError.wrongFolder
        }
        // Accept either a .git directory or a worktree/submodule .git file.
        // The user explicitly selects the original folder; reauthorization
        // must not require a remote (local-only repos are supported) or rewrite it.
        let bookmark = try vaultBookmarkAccess.create(url)
        repos[idx].customVaultBookmarkData = bookmark
        guard saveRepos() else {
            repos[idx] = original
            throw VaultAccessError.persistenceFailed
        }
        releaseVaultScope(for: repoID)
        resolvedCustomURLs[repoID] = url
        accessingSecurityScope.insert(repoID)
        vaultAccessErrors.removeValue(forKey: repoID)
        adopted = true
        detectChanges(repoID: repoID)
    }

    private func workingCopyURL(root: URL, repo: RepoConfig) -> URL {
        if let path = repo.customVaultRelativePath, !path.isEmpty {
            return root.appendingPathComponent(path, isDirectory: true)
        }
        return repo.customLocationIsParent
            ? root.appendingPathComponent(repo.vaultFolderName, isDirectory: true) : root
    }

    private func releaseVaultScope(for repoID: UUID) {
        clearCommitHistoryCache(for: repoID)
        if accessingSecurityScope.remove(repoID) != nil, let url = resolvedCustomURLs[repoID] {
            vaultBookmarkAccess.stop(url)
        }
        resolvedCustomURLs.removeValue(forKey: repoID)
    }

    func clearCustomLocation(for repoID: UUID) {
        releaseVaultScope(for: repoID)
        vaultAccessErrors.removeValue(forKey: repoID)
        if let idx = repoIndex(id: repoID) {
            repos[idx].customVaultBookmarkData = nil
            saveRepos()
        }
    }

    /// Moves a repo's vault to a new parent directory.
    ///
    /// The caller must already hold a security-scoped resource on `newParentURL`
    /// (typically from a `fileImporter` selection). On success, ownership of
    /// that scope is transferred to `AppState` and tracked in
    /// `accessingSecurityScope`. On failure the caller is responsible for
    /// releasing it.
    func moveVaultLocation(for repoID: UUID, to newParentURL: URL, bookmark: Data) throws {
        guard let idx = repoIndex(id: repoID) else {
            throw MoveVaultError.repoNotFound
        }

        let repo = repos[idx]
        let currentURL = try requireVaultURL(for: repoID)
        let destinationURL = newParentURL.appendingPathComponent(repo.vaultFolderName, isDirectory: true)

        guard !FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw MoveVaultError.destinationExists
        }

        // If the source vault lives in a user-picked custom location, we need
        // its security scope live during the move. The default in-app vault
        // (Documents directory) is always accessible without a scope.
        if resolvedCustomURLs[repoID] != nil, !accessingSecurityScope.contains(repoID) {
            throw MoveVaultError.bookmarkFailed
        }

        try FileManager.default.moveItem(at: currentURL, to: destinationURL)

        // Release the old custom-location scope (if any) now that the source
        // is gone, then hand the new parent's scope — already held by the
        // caller — over to AppState.
        clearCustomLocation(for: repoID)

        repos[idx].customVaultBookmarkData = bookmark
        repos[idx].customLocationIsParent = true
        saveRepos()

        resolvedCustomURLs[repoID] = newParentURL
        accessingSecurityScope.insert(repoID)

        detectChanges(repoID: repoID)
    }

    enum MoveVaultError: LocalizedError {
        case repoNotFound
        case destinationExists
        case bookmarkFailed

        var errorDescription: String? {
            switch self {
            case .repoNotFound: String(localized: "Repository not found")
            case .destinationExists: String(localized: "A folder with the same name already exists at the chosen location")
            case .bookmarkFailed: String(localized: "Could not access the selected folder")
            }
        }
    }

    private func resolveVaultBookmark(for repoID: UUID) {
        guard let repo = repo(id: repoID), let data = repo.customVaultBookmarkData else { return }
        releaseVaultScope(for: repoID)
        guard let resolved = try? vaultBookmarkAccess.resolve(data) else {
            vaultAccessErrors[repoID] = .unresolvedBookmark
            return
        }
        guard vaultBookmarkAccess.start(resolved.url) else {
            vaultAccessErrors[repoID] = .deniedScope
            return
        }
        accessingSecurityScope.insert(repoID)
        resolvedCustomURLs[repoID] = resolved.url
        vaultAccessErrors.removeValue(forKey: repoID)
        if resolved.isStale, let bookmark = try? vaultBookmarkAccess.create(resolved.url),
           let idx = repoIndex(id: repoID) {
            repos[idx].customVaultBookmarkData = bookmark
            if !saveRepos() { repos[idx].customVaultBookmarkData = data }
        }
    }

    // MARK: - Moved working copies (issue #50)

    /// Re-resolves security-scoped bookmarks when the app returns to the
    /// foreground. A folder moved by another app (or a container migration)
    /// while GitSync.md was suspended otherwise stays cached at its old path.
    /// Healthy grants whose path is unchanged are left alone, and a transient
    /// resolution failure never revokes access that still works.
    func refreshVaultBookmarks() {
        if isDemoMode { return }
        for repo in repos {
            guard let data = repo.customVaultBookmarkData else { continue }
            if isSyncing && syncingRepoID == repo.id { continue }
            if (backgroundSyncFlightCounts[repo.id] ?? 0) > 0 { continue }
            let current = resolvedCustomURLs[repo.id]
            guard let resolved = try? vaultBookmarkAccess.resolve(data) else {
                // Keep a working grant; only an already-broken one is retried.
                if vaultAccessErrors[repo.id] != nil || current == nil { resolveVaultBookmark(for: repo.id) }
                continue
            }
            let moved = current.map { Self.canonicalFilePath(for: $0) != Self.canonicalFilePath(for: resolved.url) } ?? true
            if moved || vaultAccessErrors[repo.id] != nil {
                if moved, let current {
                    DebugLogger.shared.info("storage", "Folder moved; following its bookmark",
                                            detail: "\(repo.displayName): \(current.lastPathComponent) → \(resolved.url.lastPathComponent)")
                }
                resolveVaultBookmark(for: repo.id)
            }
        }
    }

    /// The working-copy URL a repo's settings point at, even while it is marked
    /// unavailable. Nil when its grant root is not resolved and accessible.
    private func expectedWorkingCopyURL(for repo: RepoConfig) -> (root: URL, url: URL)? {
        if repo.customVaultBookmarkData != nil {
            guard let root = resolvedCustomURLs[repo.id] else { return nil }
            let homePath = Self.canonicalFilePath(for: URL(fileURLWithPath: NSHomeDirectory()))
            guard accessingSecurityScope.contains(repo.id) || Self.canonicalFilePath(for: root).hasPrefix(homePath + "/") else { return nil }
            return (root, workingCopyURL(root: root, repo: repo))
        }
        let docs = Self.appDocumentsDirectory
        if let relativePath = repo.customVaultRelativePath {
            return (docs, docs.appendingPathComponent(relativePath, isDirectory: true))
        }
        return (docs, repo.defaultVaultURL)
    }

    /// Finds a cloned vault whose working-copy folder was renamed in place
    /// (issue #50) and repoints the vault at it. A sibling is adopted only when
    /// it is the one folder that is this vault's repository: same remote, HEAD
    /// at the saved commit, and not used by another vault. Nothing on disk is
    /// written. Returns whether the vault was repointed.
    @discardableResult
    func relocateMovedWorkingCopy(repoID: UUID) -> Bool {
        guard !isDemoMode, let repo = repo(id: repoID), repo.isCloned,
              let expected = expectedWorkingCopyURL(for: repo) else { return false }
        let fm = FileManager.default
        let expectedGit = expected.url.appendingPathComponent(".git")
        guard !fm.fileExists(atPath: expectedGit.path) else { return false }
        // A bookmark that is the working copy itself follows renames through
        // bookmark resolution; its siblings are outside the grant.
        let rootPath = Self.canonicalFilePath(for: expected.root)
        guard Self.canonicalFilePath(for: expected.url) != rootPath else { return false }
        let parent = expected.url.deletingLastPathComponent()
        let parentPath = Self.canonicalFilePath(for: parent)
        guard parentPath == rootPath || parentPath.hasPrefix(rootPath + "/"),
              let names = try? fm.contentsOfDirectory(atPath: parent.path) else { return false }

        let expectedRemote = GitRemoteURL.cloneURLString(from: repo.repoURL) ?? repo.repoURL
        let expectedIdentity = expectedRemote.isEmpty ? nil : Self.remoteIdentity(expectedRemote)
        let otherPaths = Set(repos.filter { $0.id != repoID }.compactMap { other -> String? in
            guard let url = vaultURL(for: other.id) ?? expectedWorkingCopyURL(for: other)?.url else { return nil }
            return Self.canonicalFilePath(for: url).lowercased()
        })
        let candidates = names.filter { !$0.hasPrefix(".") && $0 != expected.url.lastPathComponent }.compactMap { name -> URL? in
            let candidate = parent.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            let gitDir = candidate.appendingPathComponent(".git", isDirectory: true)
            guard fm.fileExists(atPath: gitDir.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  !otherPaths.contains(Self.canonicalFilePath(for: candidate).lowercased()),
                  Self.headCommitSHA(gitDir: gitDir) == repo.gitState.commitSHA else { return nil }
            let remotes = (try? String(contentsOf: gitDir.appendingPathComponent("config"), encoding: .utf8))
                .map(Self.remoteURLs(inGitConfig:)) ?? []
            if let expectedIdentity {
                guard remotes.contains(where: { Self.remoteIdentity($0) == expectedIdentity }) else { return nil }
            } else if !remotes.isEmpty {
                return nil
            }
            return candidate
        }
        guard candidates.count == 1, let found = candidates.first, let index = repoIndex(id: repoID) else {
            if candidates.count > 1 {
                DebugLogger.shared.info("storage", "Several folders match a moved vault; not choosing one",
                                        detail: "\(repo.displayName): \(candidates.map(\.lastPathComponent).joined(separator: ", "))")
            }
            return false
        }
        let previous = repos[index]
        let newName = found.lastPathComponent
        repos[index].vaultFolderName = newName
        if let relativePath = previous.customVaultRelativePath, !relativePath.isEmpty {
            var components = relativePath.split(separator: "/").map(String.init)
            components.removeLast()
            components.append(newName)
            repos[index].customVaultRelativePath = components.joined(separator: "/")
        }
        guard saveRepos() else {
            repos[index] = previous
            return false
        }
        vaultAccessErrors.removeValue(forKey: repoID)
        clearCommitHistoryCache(for: repoID)
        DebugLogger.shared.info("storage", "Found a renamed vault folder and reconnected it",
                                detail: "\(repo.displayName): \(expected.url.lastPathComponent) → \(newName)")
        return true
    }

    /// The commit `HEAD` points at, read from files (no libgit2, no locks).
    nonisolated static func headCommitSHA(gitDir: URL) -> String? {
        guard let head = try? String(contentsOf: gitDir.appendingPathComponent("HEAD"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        guard head.hasPrefix("ref:") else { return head.isEmpty ? nil : head }
        let ref = head.dropFirst(4).trimmingCharacters(in: .whitespaces)
        guard !ref.split(separator: "/").contains(where: { $0 == ".." }) else { return nil }
        if let loose = try? String(contentsOf: gitDir.appendingPathComponent(ref), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !loose.isEmpty {
            return loose
        }
        guard let packed = try? String(contentsOf: gitDir.appendingPathComponent("packed-refs"), encoding: .utf8) else { return nil }
        for line in packed.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") && !line.hasPrefix("^") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2, parts[1] == ref { return String(parts[0]) }
        }
        return nil
    }

    /// Clears `.unavailableFolder` once the expected working copy is back (for
    /// example a renamed folder restored to its original name), or repoints the
    /// vault at its renamed folder. Returns whether the vault is usable again.
    private func recoverUnavailableWorkingCopy(_ repo: RepoConfig) -> Bool {
        guard vaultAccessErrors[repo.id] == .unavailableFolder,
              let expected = expectedWorkingCopyURL(for: repo) else { return false }
        if FileManager.default.fileExists(atPath: expected.url.appendingPathComponent(".git").path) {
            vaultAccessErrors.removeValue(forKey: repo.id)
            return true
        }
        return relocateMovedWorkingCopy(repoID: repo.id)
    }

    /// A false hasGitDirectory is not proof of deletion in a File Provider folder.
    private func preserveUnavailableExternalRepo(_ repo: RepoConfig) -> Bool {
        guard repo.customVaultBookmarkData != nil else { return false }
        vaultAccessErrors[repo.id] = .unavailableFolder
        clearCommitHistoryCache(for: repo.id)
        return true
    }

    // MARK: - Filesystem Validation

    /// Reset missing app-managed clones only. For external providers, a failed
    /// existence check cannot distinguish deletion from access loss/offline state.
    func validateClonedRepos() {
        if isDemoMode { return }
        var didChange = false
        for (index, repo) in repos.enumerated() where repo.isCloned {
            _ = recoverUnavailableWorkingCopy(repo)
            if let candidate = vaultURL(for: repo.id),
               !FileManager.default.fileExists(atPath: candidate.appendingPathComponent(".git").path) {
                _ = relocateMovedWorkingCopy(repoID: repo.id)
            }
            let repo = repos[index]
            guard hasLocalRepositoryAccess(repoID: repo.id), let vaultDir = vaultURL(for: repo.id) else { continue }
            if repo.customVaultBookmarkData != nil && !FileManager.default.isReadableFile(atPath: vaultDir.path) {
                _ = preserveUnavailableExternalRepo(repo)
                continue
            }
            let gitService = gitRepositoryFactory(vaultDir)

            if !gitService.hasGitDirectory {
                if preserveUnavailableExternalRepo(repo) { continue }
                repos[index].gitState = .empty
                changeCounts[repo.id] = 0
                statusEntriesByRepo[repo.id] = []
                syncStateByRepo[repo.id] = .unknown
                diffByRepo[repo.id] = .empty
                branchesByRepo[repo.id] = .empty
                conflictSessionByRepo[repo.id] = .none
                clearCommitHistoryCache(for: repo.id)
                commitHistoryByRepo[repo.id] = []
                commitHistoryHasMoreByRepo[repo.id] = false
                commitDetailByRepo[repo.id] = [:]
                stashesByRepo[repo.id] = []
                didChange = true
            } else {
                // Older published/imported folders have no companion metadata.
                // Repair only missing metadata; preserve in-flight handoffs.
                try? prepareMissingObsidianConnection(for: repo)
            }
        }
        if didChange {
            saveRepos()
        }
    }

    // MARK: - Change Detection

    func scheduleInitialChangeDetectionIfNeeded() {
        guard !didScheduleInitialChangeDetection else { return }
        didScheduleInitialChangeDetection = true
        refreshClonedRepos(deferredBy: 0.75, skipIfRecentlyStartedWithin: 10)
    }

    func refreshClonedRepos(deferredBy delay: TimeInterval = 0, skipIfRecentlyStartedWithin interval: TimeInterval? = nil) {
        let repoIDs = repos.filter(\.isCloned).map(\.id)
        guard !repoIDs.isEmpty else { return }

        Task {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            for repoID in repoIDs {
                detectChanges(repoID: repoID, skipIfRecentlyStartedWithin: interval)
            }
        }
    }

    func detectChanges(repoID: UUID, skipIfRecentlyStartedWithin interval: TimeInterval? = nil) {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }
        // No status scan while this repository is being cloned (issue #344).
        if cloneInFlightRepoIDs.contains(repoID) { return }
        guard let vaultDir = vaultURL(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            // A renamed working-copy folder is followed, not forgotten (#50).
            if relocateMovedWorkingCopy(repoID: repoID) {
                detectChanges(repoID: repoID, skipIfRecentlyStartedWithin: interval)
                return
            }
            if preserveUnavailableExternalRepo(repo) { return }
            // .git directory was removed — reset cloned state
            if let idx = repoIndex(id: repoID) {
                repos[idx].gitState = .empty
                saveRepos()
            }
            changeCounts[repoID] = 0
            statusEntriesByRepo[repoID] = []
            syncStateByRepo[repoID] = .unknown
            diffByRepo[repoID] = .empty
            branchesByRepo[repoID] = .empty
            conflictSessionByRepo[repoID] = .none
            clearCommitHistoryCache(for: repoID)
            commitHistoryByRepo[repoID] = []
            commitHistoryHasMoreByRepo[repoID] = false
            commitDetailByRepo[repoID] = [:]
            stashesByRepo[repoID] = []
            return
        }

        let now = Date()
        if let interval,
           let lastStartedAt = lastChangeDetectionStartedAt[repoID],
           now.timeIntervalSince(lastStartedAt) < interval {
            return
        }

        if changeDetectionInFlight.contains(repoID) {
            pendingChangeDetection.insert(repoID)
            return
        }
        changeDetectionInFlight.insert(repoID)
        lastChangeDetectionStartedAt[repoID] = now

        let startedAt = now
        let startedGeneration = repoMutationGeneration[repoID] ?? 0
        let repoName = repo.displayName
        Task(priority: .utility) {
            do {
                let info = try await gitService.repoInfo()
                let isStale = startedGeneration != (repoMutationGeneration[repoID] ?? 0)
                    || vaultURL(for: repoID) != vaultDir || !hasLocalRepositoryAccess(repoID: repoID)
                if !isStale, let idx = repoIndex(id: repoID) {
                    // A shared working copy can be committed or switched by another
                    // Git client. Adopt its observed HEAD, not the configured sync
                    // branch, and leave last-sync/file metadata untouched.
                    let headChanged = repos[idx].gitState.commitSHA != info.commitSHA
                    let branchChanged = repos[idx].gitState.branch != info.branch
                    if headChanged || branchChanged {
                        repos[idx].gitState.commitSHA = info.commitSHA
                        repos[idx].gitState.branch = info.branch
                        if headChanged { clearCommitHistoryCache(for: repoID) }
                        if branchChanged { branchesByRepo[repoID] = .empty }
                        saveRepos()
                    }
                    changeCounts[repoID] = info.changeCount
                    statusEntriesByRepo[repoID] = info.statusEntries
                    syncStateByRepo[repoID] = info.syncState
                    diffByRepo[repoID] = .empty
                }
                lastStatusCheckDate = Date()

                let elapsed = Date().timeIntervalSince(startedAt)
                if elapsed > 2 {
                    let staleSuffix = isStale ? ", discarded stale result" : ""
                    DebugLogger.shared.info(
                        "status",
                        "Status refresh was slow",
                        detail: "\(repoName): \(String(format: "%.1f", elapsed))s, \(info.statusEntries.count) entries\(staleSuffix)"
                    )
                }
            } catch {
                let isStale = startedGeneration != (repoMutationGeneration[repoID] ?? 0)
                    || vaultURL(for: repoID) != vaultDir || !hasLocalRepositoryAccess(repoID: repoID)
                if !isStale {
                    changeCounts[repoID] = 0
                    statusEntriesByRepo[repoID] = []
                    syncStateByRepo[repoID] = .unknown
                    diffByRepo[repoID] = .empty
                    branchesByRepo[repoID] = .empty
                    conflictSessionByRepo[repoID] = .none
                    clearCommitHistoryCache(for: repoID)
                    commitHistoryByRepo[repoID] = []
                    commitHistoryHasMoreByRepo[repoID] = false
                    commitDetailByRepo[repoID] = [:]
                    stashesByRepo[repoID] = []
                }
            }

            await refreshIndexLockStatus(repoID: repoID, vaultURL: vaultDir)

            let shouldRunAgain = pendingChangeDetection.remove(repoID) != nil
            changeDetectionInFlight.remove(repoID)
            if shouldRunAgain {
                detectChanges(repoID: repoID)
            }
        }
    }

    // MARK: - Stale index lock (issue #66)

    func refreshIndexLockStatus(repoID: UUID, vaultURL url: URL? = nil) async {
        guard !isDemoMode, let url = url ?? vaultURL(for: repoID) else {
            indexLockByRepo[repoID] = nil
            return
        }
        let service = LocalGitService(localURL: url)
        // The status hides this app's own stale locks (issue #180). Clear
        // them now rather than at the next sync, so another Git app on the
        // vault isn't blocked by a lock the Git tab doesn't show. Skipped
        // while an operation holds the repository: its lease already did it.
        if await service.hasOwnStaleLocks(),
           let serialized = try? serializedRepository(repoID: repoID) {
            await serialized.recoverOwnStaleLocksIfIdle()
        }
        // A running clone, pull or commit holds index.lock on purpose, and
        // reporting it would offer "Remove Lock" mid-operation. Probe only
        // while idle; the operation's own completion refreshes this again.
        if let serialized = try? serializedRepository(repoID: repoID) {
            guard let status = try? await serialized.withLeaseIfIdle({ _ in
                await service.indexLockStatus()
            }) else { return }
            guard vaultURL(for: repoID) == url else { return }
            indexLockByRepo[repoID] = status
            return
        }
        let status = await service.indexLockStatus()
        guard vaultURL(for: repoID) == url else { return }
        indexLockByRepo[repoID] = status
    }

    /// Removes a lingering `index.lock` the user confirmed is stale. Runs under
    /// the repository lease so it can never race an in-app Git operation, and
    /// the service refuses a lock that changed or is brand new (another Git
    /// app may be writing).
    @discardableResult
    func removeStaleIndexLock(repoID: UUID) async -> Bool {
        guard let expected = indexLockByRepo[repoID] else { return true }
        guard !(isSyncing && syncingRepoID == repoID),
              (backgroundSyncFlightCounts[repoID] ?? 0) == 0 else {
            showError(message: String(localized: "A sync is running for this vault. Wait for it to finish, then try again."))
            return false
        }
        do {
            let serialized = try serializedRepository(repoID: repoID)
            let url = try requireVaultURL(for: repoID)
            try await serialized.withLease { _ in
                try await LocalGitService(localURL: url).removeStaleIndexLock(expected: expected)
            }
            DebugLogger.shared.info("git", "Removed stale index.lock", detail: expected.lockPath)
        } catch LocalGitError.indexLocked {
            await refreshIndexLockStatus(repoID: repoID)
            showError(message: String(localized: "The lock changed or was just created, so another Git app may be using this repository. Close other Git apps, wait a few seconds, then try again."))
            return false
        } catch {
            showError(error)
            return false
        }
        await refreshIndexLockStatus(repoID: repoID)
        detectChanges(repoID: repoID)
        showToast(TideToastItem(kind: .info, title: String(localized: "Lock removed"),
                                detail: String(localized: "Git can use this repository again."), action: nil))
        return indexLockByRepo[repoID] == nil
    }

    /// Fetches `origin` without touching the working copy, then refreshes the
    /// branch inventory so ahead/behind counts reflect the new remote refs and
    /// tells the user what the fetch found (issue #67: a successful fetch used
    /// to finish with no visible change at all).
    @discardableResult
    func fetchRemote(repoID: UUID) async -> Bool {
        guard let repo = repo(id: repoID), repo.isCloned else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return false
        }
        if isDemoMode {
            showToast(TideToastItem(kind: .info, title: String(localized: "Up to date"),
                                    detail: String(localized: "No new commits on the remote."), action: nil))
            return true
        }
        if isOffline {
            showError(message: String(localized: "You're offline. Connect to the internet to fetch."))
            return false
        }
        guard !isSyncing else { return false }
        guard let vaultDir = vaultURLForOperation(for: repoID) else { return false }
        guard gitRepositoryFactory(vaultDir).hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return false
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Fetching...")
        defer {
            isSyncing = false
            syncingRepoID = nil
            syncProgress = ""
        }

        let credentials = authPayload(for: repo)
        do {
            let serialized = try serializedRepository(repoID: repoID)
            try await serialized.withLease { repository in
                guard repository.hasGitDirectory else { throw LocalGitError.notCloned }
                try await repository.fetchRemote(pat: credentials)
            }
        } catch {
            showError(error)
            return false
        }

        await loadBranches(repoID: repoID)
        detectChanges(repoID: repoID)
        scheduleWidgetSnapshot()

        let current = branchesByRepo[repoID]?.local.first(where: \.isCurrent)
        let result = Self.fetchResultToast(
            branch: current?.shortName,
            upstream: current?.upstreamShortName,
            ahead: current?.aheadBy ?? 0,
            behind: current?.behindBy ?? 0
        )
        fetchResultByRepo[repoID] = result
        showToast(result)
        return true
    }

    static func fetchResultToast(branch: String?, upstream: String?, ahead: Int, behind: Int) -> TideToastItem {
        guard let branch, upstream != nil else {
            return TideToastItem(
                kind: .info,
                title: String(localized: "Fetched"),
                detail: String(localized: "This branch has no remote tracking branch to compare against."),
                action: nil
            )
        }
        if behind == 0 {
            return TideToastItem(
                kind: .info,
                title: String(localized: "Up to date"),
                detail: ahead > 0
                    ? String(localized: "No new remote commits. \(branch) has \(ahead) local commit(s) to push.")
                    : String(localized: "No new commits on the remote."),
                action: nil
            )
        }
        return TideToastItem(
            kind: .info,
            title: behind == 1
                ? String(localized: "1 new commit")
                : String(localized: "\(behind) new commits"),
            detail: ahead > 0
                ? String(localized: "\(branch) has diverged from the remote. Pull to reconcile.")
                : String(localized: "Pull to update \(branch)."),
            action: nil
        )
    }

    func loadUnifiedDiff(repoID: UUID, path: String? = nil) async {
        guard let repo = repo(id: repoID), repo.isCloned else {
            diffByRepo[repoID] = .empty
            return
        }
        if isDemoMode {
            diffByRepo[repoID] = .empty
            return
        }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            diffByRepo[repoID] = .empty
            return
        }

        do {
            diffByRepo[repoID] = try await gitService.unifiedDiff(path: path)
        } catch {
            diffByRepo[repoID] = .empty
            showError(error)
        }
    }

    func loadBranches(repoID: UUID) async {
        guard let repo = repo(id: repoID), repo.isCloned else {
            branchesByRepo[repoID] = .empty
            return
        }
        if isDemoMode {
            branchesByRepo[repoID] = .empty
            return
        }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            branchesByRepo[repoID] = .empty
            return
        }

        do {
            branchesByRepo[repoID] = try await gitService.listBranches()
        } catch {
            branchesByRepo[repoID] = .empty
            showError(error)
        }
    }

    func loadConflictSession(repoID: UUID) async {
        guard let repo = repo(id: repoID), repo.isCloned else {
            conflictSessionByRepo[repoID] = .none
            return
        }
        if isDemoMode {
            conflictSessionByRepo[repoID] = .none
            return
        }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            conflictSessionByRepo[repoID] = .none
            return
        }

        do {
            conflictSessionByRepo[repoID] = try await gitService.conflictSession()
        } catch {
            conflictSessionByRepo[repoID] = .none
            showError(error)
        }
    }

    func resolveConflictFile(repoID: UUID, path: String, strategy: ConflictResolutionStrategy) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        do {
            try await gitService.resolveConflict(path: path, strategy: strategy)
            detectChanges(repoID: repoID)
            await loadConflictSession(repoID: repoID)
        } catch {
            await loadConflictSession(repoID: repoID)
            showError(error)
        }
    }

    func loadConflictDetail(repoID: UUID, path: String) async -> ConflictFileDetail? {
        guard let repo = repo(id: repoID), repo.isCloned else { return nil }
        if isDemoMode { return nil }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return nil }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else { return nil }

        do {
            return try await gitService.conflictDetail(path: path)
        } catch {
            showError(error)
            return nil
        }
    }

    /// Returns `true` when the file was resolved; on failure an error is shown and `false` returned.
    @discardableResult
    func resolveConflictWithContent(
        repoID: UUID,
        path: String,
        content: Data,
        additionalPathsToRemove: [String] = []
    ) async -> Bool {
        guard let repo = repo(id: repoID), repo.isCloned else { return false }
        if isDemoMode { return false }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return false }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return false
        }

        #if DEBUG
        // E2E hooks (debug builds only): hold the resolution open so the busy UI
        // can be inspected, and make it fail like an unwritable working-tree file.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-UITestConflictResolveDelay"), i + 1 < args.count,
           let seconds = Double(args[i + 1]) {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        if args.contains("-UITestConflictResolveFails") {
            await loadConflictSession(repoID: repoID)
            showError(message: String(localized: "Could not write the resolved file (test failure)."))
            return false
        }
        #endif

        do {
            try await gitService.resolveConflictWithContent(
                path: path,
                content: content,
                additionalPathsToRemove: additionalPathsToRemove
            )
            detectChanges(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            return true
        } catch {
            await loadConflictSession(repoID: repoID)
            showError(error)
            return false
        }
    }

    /// Auto-commit local edits, then attempt a merge with the remote-tracking
    /// branch. This is the unblock path from the "Local edits detected" banner:
    /// the user can't pull because there are uncommitted changes, and we'd
    /// rather create a real commit + merge (so any conflicts surface in the
    /// conflict editor) than block them with no in-app way forward.
    func commitLocalAndAttemptMerge(repoID: UUID, message: String) async {
        guard let repo = repo(id: repoID), repo.isCloned, !isDemoMode else { return }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let commitMessage = trimmed.isEmpty
            ? String(localized: "Local changes from GitSync.md")
            : trimmed
        let currentBranch = repo.gitState.branch.isEmpty ? "main" : repo.gitState.branch
        let upstreamName = "origin/\(currentBranch)"
        let credentials = authPayload(for: repo)

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Committing local changes...")
        pullOutcomeByRepo.removeValue(forKey: repoID)
        defer { isSyncing = false; syncingRepoID = nil }

        do {
            let serialized = try serializedRepository(repoID: repoID)
            let execution = try await serialized.withLease { repository in
                guard repository.hasGitDirectory else { throw LocalGitError.notCloned }
                guard !(try await repository.conflictSession()).isActive else {
                    throw LocalGitError.commitFailed(String(localized: "Resolve the active Git conflict before committing or pushing."))
                }
                try await repository.stageAll()

                let committedSHA: String?
                do {
                    committedSHA = try await repository.commitLocal(
                        message: commitMessage,
                        authorName: repo.authorName,
                        authorEmail: repo.authorEmail
                    )
                } catch LocalGitError.noChanges {
                    committedSHA = nil
                }

                let mergeResult: MergeResult
                do {
                    mergeResult = try await repository.mergeBranch(
                        name: upstreamName,
                        authorName: repo.authorName,
                        authorEmail: repo.authorEmail
                    )
                } catch LocalGitError.mergeConflictsDetected {
                    return CommitMergeExecution(
                        committedSHA: committedSHA,
                        mergeResult: nil,
                        mergeConflicted: true,
                        mergeErrorMessage: nil,
                        pushErrorMessage: nil
                    )
                } catch {
                    return CommitMergeExecution(
                        committedSHA: committedSHA,
                        mergeResult: nil,
                        mergeConflicted: false,
                        mergeErrorMessage: error.localizedDescription,
                        pushErrorMessage: nil
                    )
                }

                var pushErrorMessage: String?
                if committedSHA != nil || mergeResult.kind != .upToDate {
                    do {
                        try await repository.pushCurrentBranch(pat: credentials)
                    } catch {
                        pushErrorMessage = error.localizedDescription
                    }
                }
                return CommitMergeExecution(
                    committedSHA: committedSHA,
                    mergeResult: mergeResult,
                    mergeConflicted: false,
                    mergeErrorMessage: nil,
                    pushErrorMessage: pushErrorMessage
                )
            }

            markRepositoryMutated(repoID: repoID)
            if let currentIndex = repoIndex(id: repoID) {
                if let mergeResult = execution.mergeResult,
                   mergeResult.kind == .fastForwarded || mergeResult.kind == .mergeCommitted {
                    repos[currentIndex].gitState.commitSHA = mergeResult.newCommitSHA
                } else if let committedSHA = execution.committedSHA {
                    repos[currentIndex].gitState.commitSHA = committedSHA
                }
                if execution.committedSHA != nil
                    || execution.mergeConflicted
                    || execution.mergeResult.map({ $0.kind != .upToDate }) == true {
                    repos[currentIndex].gitState.lastSyncDate = Date()
                    saveRepos()
                    clearCommitHistoryCache(for: repoID)
                }
            }

            if execution.mergeConflicted {
                await loadConflictSession(repoID: repoID)
                setPullOutcome(
                    repoID: repoID,
                    kind: .diverged,
                    message: String(localized: "Merge has conflicts — tap a conflicted file to resolve")
                )
            } else if let message = execution.mergeErrorMessage ?? execution.pushErrorMessage {
                setPullOutcome(repoID: repoID, kind: .failed, message: message)
                showError(message: message)
            } else if let mergeResult = execution.mergeResult {
                switch mergeResult.kind {
                case .upToDate:
                    setPullOutcome(
                        repoID: repoID,
                        kind: execution.committedSHA == nil ? .upToDate : .fastForwarded,
                        message: execution.committedSHA == nil
                            ? String(localized: "Already up to date")
                            : String(localized: "Committed and pushed successfully")
                    )
                case .fastForwarded, .mergeCommitted:
                    setPullOutcome(
                        repoID: repoID,
                        kind: .fastForwarded,
                        message: String(localized: "Merged and pushed successfully")
                    )
                }
            }

            detectChanges(repoID: repoID)
            await loadBranches(repoID: repoID)
        } catch {
            showError(error)
        }
    }

    func cancelPendingLFSAutoTracking() {
        pendingLFSAutoTrackingConfirmation = nil
    }

    @discardableResult
    private func handleSSHHostKeyTrustIfNeeded(
        _ error: Error,
        repoID: UUID,
        operation: SSHHostKeyTrustRequest.Operation
    ) -> Bool {
        guard case LocalGitError.sshHostKeyTrustRequired(let trustError) = error else {
            return false
        }
        switch trustError {
        case .unknownHostKey:
            DebugLogger.shared.warning(
                "security",
                "SSH host key requires trust",
                detail: trustError.localizedDescription
            )
        case .changedHostKey:
            DebugLogger.shared.error(
                "security",
                "SSH host key changed; connection blocked",
                detail: trustError.localizedDescription
            )
        }
        pendingSSHHostKeyTrustRequest = SSHHostKeyTrustRequest(
            repoID: repoID,
            operation: operation,
            trustError: trustError
        )
        syncProgress = String(localized: "SSH host key needs trust")
        return true
    }

    func trustPendingSSHHostKeyAndRetry() async {
        guard let request = pendingSSHHostKeyTrustRequest else { return }
        do {
            try sshHostKeyTrustStore.trust(
                algorithm: request.algorithm,
                fingerprint: request.fingerprintToTrust,
                host: request.host,
                port: request.port
            )
            DebugLogger.shared.info(
                "security",
                "Trusted SSH host key",
                detail: "\(request.host):\(request.port) \(request.algorithm) \(request.fingerprintToTrust)"
            )
        } catch {
            pendingSSHHostKeyTrustRequest = nil
            showError(error, category: "security")
            return
        }

        let operation = request.operation
        let repoID = request.repoID
        pendingSSHHostKeyTrustRequest = nil

        switch operation {
        case .clone:
            await clone(repoID: repoID)
        case .pull:
            _ = await pull(repoID: repoID)
            // The trust failure may have come from Git LFS hydration rather
            // than the git transport. A retried pull that now reports
            // up-to-date would skip hydration entirely, leaving pointer
            // stubs on disk, so finish the sync explicitly.
            await retryLFSHydration(repoID: repoID)
        case .pushCurrentBranch:
            _ = await pushCurrentBranch(repoID: repoID)
        case .pushCommit(let message):
            _ = await push(repoID: repoID, message: message)
        case .hydrateLFS:
            await retryLFSHydration(repoID: repoID)
        }
    }

    /// Re-runs Git LFS hydration after the user trusted an SSH host key that
    /// blocked hydration at clone time (the clone itself already finished).
    func retryLFSHydration(repoID: UUID) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        guard let url = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(url)
        do {
            let result = try await gitService.hydrateLFSObjects(pat: authPayload(for: repo))
            if result.checkedOutCount > 0 {
                DebugLogger.shared.info(
                    "lfs",
                    "Hydrated Git LFS files after trusting host key",
                    detail: "\(result.checkedOutCount) files"
                )
                detectChanges(repoID: repoID)
            }
        } catch {
            if !handleSSHHostKeyTrustIfNeeded(error, repoID: repoID, operation: .hydrateLFS) {
                showError(error, category: "lfs")
            }
        }
    }

    func cancelPendingSSHHostKeyTrust() {
        guard let request = pendingSSHHostKeyTrustRequest else { return }
        pendingSSHHostKeyTrustRequest = nil
        let hostPort = "\(request.host):\(request.port)"
        DebugLogger.shared.warning(
            "security",
            "SSH host key rejected by user",
            detail: "\(hostPort) \(request.algorithm) \(request.fingerprintToTrust)"
        )
        let message: String
        switch request.operation {
        case .clone:
            message = String(localized: "Clone cancelled: the SSH host key for \(hostPort) was not trusted.")
        default:
            message = String(localized: "Sync stopped: the SSH host key for \(hostPort) was not trusted.")
        }
        syncProgress = message
        showError(message: message, category: "security")
    }

    func loadStashes(repoID: UUID) async {
        guard let repo = repo(id: repoID), repo.isCloned else {
            stashesByRepo[repoID] = []
            return
        }
        if isDemoMode {
            stashesByRepo[repoID] = []
            return
        }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            stashesByRepo[repoID] = []
            return
        }

        do {
            stashesByRepo[repoID] = try await gitService.listStashes()
        } catch {
            stashesByRepo[repoID] = []
            showError(error)
        }
    }

    func saveStash(repoID: UUID, message: String = "", includeUntracked: Bool = true) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        do {
            _ = try await gitService.saveStash(
                message: message,
                authorName: repo.authorName,
                authorEmail: repo.authorEmail,
                includeUntracked: includeUntracked
            )
            detectChanges(repoID: repoID)
            await loadStashes(repoID: repoID)
        } catch {
            showError(error)
        }
    }

    /// A displayed stash number is only a position in a mutable reflog.
    /// Resolve the captured identity while holding the same lease as mutation.
    nonisolated private static func resolveStashIndex(
        repository: any GitRepositoryProtocol, index: Int, oid: String?
    ) async throws -> Int {
        guard let oid else { return index }
        guard let entry = try await repository.listStashes().first(where: { $0.oid == oid }) else {
            throw LocalGitError.stashNotFound(index)
        }
        return entry.index
    }

    func applyStash(repoID: UUID, index: Int, expectedOID: String? = nil, reinstateIndex: Bool = false) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        let selectedOID = expectedOID ?? stashesByRepo[repoID]?.first(where: { $0.index == index })?.oid
        do {
            let serialized = try serializedRepository(repoID: repoID)
            _ = try await serialized.withLease { repository in
                let currentIndex = try await Self.resolveStashIndex(repository: repository, index: index, oid: selectedOID)
                return try await repository.applyStash(index: currentIndex, reinstateIndex: reinstateIndex)
            }
            detectChanges(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            await loadStashes(repoID: repoID)
        } catch {
            await loadStashes(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            showError(error)
        }
    }

    func popStash(repoID: UUID, index: Int, expectedOID: String? = nil, reinstateIndex: Bool = false) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        let selectedOID = expectedOID ?? stashesByRepo[repoID]?.first(where: { $0.index == index })?.oid
        do {
            let serialized = try serializedRepository(repoID: repoID)
            _ = try await serialized.withLease { repository in
                let currentIndex = try await Self.resolveStashIndex(repository: repository, index: index, oid: selectedOID)
                return try await repository.popStash(index: currentIndex, reinstateIndex: reinstateIndex)
            }
            detectChanges(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            await loadStashes(repoID: repoID)
        } catch {
            await loadStashes(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            showError(error)
        }
    }

    func dropStash(repoID: UUID, index: Int, expectedOID: String? = nil) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        let selectedOID = expectedOID ?? stashesByRepo[repoID]?.first(where: { $0.index == index })?.oid
        do {
            let serialized = try serializedRepository(repoID: repoID)
            try await serialized.withLease { repository in
                let currentIndex = try await Self.resolveStashIndex(repository: repository, index: index, oid: selectedOID)
                try await repository.dropStash(index: currentIndex)
            }
            await loadStashes(repoID: repoID)
        } catch {
            await loadStashes(repoID: repoID)
            showError(error)
        }
    }

    func loadTags(repoID: UUID) async {
        guard let repo = repo(id: repoID), repo.isCloned else {
            tagsByRepo[repoID] = []
            return
        }
        if isDemoMode {
            tagsByRepo[repoID] = []
            return
        }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            tagsByRepo[repoID] = []
            return
        }

        do {
            tagsByRepo[repoID] = try await gitService.listTags()
        } catch {
            tagsByRepo[repoID] = []
            showError(error)
        }
    }

    @discardableResult
    func createTag(repoID: UUID, name: String, targetOID: String? = nil, message: String? = nil) async -> Bool {
        guard let repo = repo(id: repoID), repo.isCloned else { return false }
        if isDemoMode { return false }

        if let issue = GitTagName.validationMessage(name) {
            showError(message: issue)
            return false
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return false }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return false
        }

        do {
            _ = try await gitService.createTag(
                name: name,
                targetOID: targetOID,
                message: message,
                authorName: repo.authorName,
                authorEmail: repo.authorEmail
            )
            await loadTags(repoID: repoID)
            return true
        } catch {
            showError(error)
            return false
        }
    }

    func deleteTag(repoID: UUID, name: String) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        do {
            try await gitService.deleteTag(name: name)
            await loadTags(repoID: repoID)
        } catch {
            showError(error)
        }
    }

    func pushTag(repoID: UUID, name: String) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        do {
            try await gitService.pushTag(name: name, pat: authPayload(for: repo))
        } catch {
            showError(error)
        }
    }

    func loadCommitHistory(repoID: UUID, pageSize: Int = 30, reset: Bool = false) async {
        guard let repo = repo(id: repoID), repo.isCloned else {
            clearCommitHistoryCache(for: repoID)
            commitHistoryByRepo[repoID] = []
            commitHistoryHasMoreByRepo[repoID] = false
            return
        }
        if isDemoMode {
            clearCommitHistoryCache(for: repoID)
            commitHistoryByRepo[repoID] = []
            commitHistoryHasMoreByRepo[repoID] = false
            return
        }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            clearCommitHistoryCache(for: repoID)
            commitHistoryByRepo[repoID] = []
            commitHistoryHasMoreByRepo[repoID] = false
            return
        }

        if reset { clearCommitHistoryCache(for: repoID) }
        let epoch = commitCacheEpochByRepo[repoID] ?? UUID()
        commitCacheEpochByRepo[repoID] = epoch
        let request = UUID()
        historyRequestByRepo[repoID] = request
        defer {
            // An obsolete completion must not release a replacement's ownership.
            if historyRequestByRepo[repoID] == request {
                historyRequestByRepo.removeValue(forKey: repoID)
            }
        }
        let existing = commitHistoryByRepo[repoID] ?? []
        let skip = existing.count
        let isCurrent = {
            self.commitCacheEpochByRepo[repoID] == epoch &&
            self.historyRequestByRepo[repoID] == request &&
            self.repo(id: repoID)?.isCloned == true && !self.isDemoMode &&
            self.hasLocalRepositoryAccess(repoID: repoID)
        }

        do {
            let page = try await gitService.commitHistory(limit: pageSize, skip: skip)
            if let commitCachePublicationHook { await commitCachePublicationHook(repoID, nil) }
            guard isCurrent() else { return }
            commitHistoryByRepo[repoID] = existing + page
            commitHistoryHasMoreByRepo[repoID] = page.count == pageSize
        } catch {
            if let commitCachePublicationHook { await commitCachePublicationHook(repoID, nil) }
            guard isCurrent() else { return }
            if reset {
                commitHistoryByRepo[repoID] = []
                commitHistoryHasMoreByRepo[repoID] = false
            }
            showError(error)
        }
    }

    func loadCommitDetail(repoID: UUID, oid: String) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        let trimmedOID = oid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOID.isEmpty else { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else { return }

        let epoch = commitCacheEpochByRepo[repoID] ?? UUID()
        commitCacheEpochByRepo[repoID] = epoch
        let request = UUID()
        detailRequestByRepo[repoID, default: [:]][trimmedOID] = request
        defer {
            if detailRequestByRepo[repoID]?[trimmedOID] == request {
                detailRequestByRepo[repoID]?.removeValue(forKey: trimmedOID)
            }
        }
        let isCurrent = {
            self.commitCacheEpochByRepo[repoID] == epoch &&
            self.detailRequestByRepo[repoID]?[trimmedOID] == request &&
            self.repo(id: repoID)?.isCloned == true && !self.isDemoMode &&
            self.hasLocalRepositoryAccess(repoID: repoID)
        }
        do {
            let detail = try await gitService.commitDetail(oid: trimmedOID)
            if let commitCachePublicationHook { await commitCachePublicationHook(repoID, trimmedOID) }
            guard isCurrent() else { return }
            var existing = commitDetailByRepo[repoID] ?? [:]
            existing[trimmedOID] = detail
            commitDetailByRepo[repoID] = existing
        } catch {
            if let commitCachePublicationHook { await commitCachePublicationHook(repoID, trimmedOID) }
            guard isCurrent() else { return }
            showError(error)
        }
    }

    @discardableResult
    func createBranch(repoID: UUID, name: String) async -> Bool {
        guard let repo = repo(id: repoID), repo.isCloned else { return false }
        if isDemoMode { return false }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return false }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return false
        }

        do {
            try await gitService.createBranch(name: name)
            await loadBranches(repoID: repoID)
            return true
        } catch {
            showError(error)
            return false
        }
    }

    func switchBranch(repoID: UUID, name: String) async {
        await performBranchCheckout(repoID: repoID) { repository in
            try await repository.switchBranch(name: name)
        }
    }

    /// Checks out a branch that so far exists only on the remote (for example
    /// one pushed from a computer) as a local branch tracking it, so later
    /// pulls and pushes go to that upstream (issue #201). A local branch of the
    /// same name is checked out instead of creating a duplicate.
    func checkoutRemoteBranch(repoID: UUID, remoteName: String) async {
        await performBranchCheckout(repoID: repoID) { repository in
            try await repository.checkoutRemoteBranch(remoteName: remoteName)
        }
    }

    private func performBranchCheckout(
        repoID: UUID,
        _ checkout: @escaping @Sendable (any GitRepositoryProtocol) async throws -> Void
    ) async {
        guard let repo = repo(id: repoID), repo.isCloned, !isDemoMode else { return }
        isSyncing = true; syncingRepoID = repoID; syncProgress = String(localized: "Switching branch...")
        defer { isSyncing = false; syncingRepoID = nil }
        do {
            let serialized = try serializedRepository(repoID: repoID)
            let info = try await serialized.withLease { repository in
                guard repository.hasGitDirectory else { throw LocalGitError.notCloned }
                try await checkout(repository)
                return try await repository.repoInfo()
            }
            markRepositoryMutated(repoID: repoID)
            if let index = repoIndex(id: repoID) {
                repos[index].gitState.branch = info.branch
                repos[index].gitState.commitSHA = info.commitSHA
                saveRepos(); clearCommitHistoryCache(for: repoID)
            }
            detectChanges(repoID: repoID); await loadBranches(repoID: repoID)
        } catch { showError(error) }
    }

    func deleteBranch(repoID: UUID, name: String) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        do {
            try await gitService.deleteBranch(name: name)
            await loadBranches(repoID: repoID)
        } catch {
            showError(error)
        }
    }

    func mergeBranch(repoID: UUID, from branchName: String) async {
        guard let repo = repo(id: repoID), repo.isCloned, !isDemoMode else { return }
        guard let url = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(url)
        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Merging branch...")
        defer { isSyncing = false; syncingRepoID = nil }

        do {
            let result = try await gitService.mergeBranch(
                name: branchName,
                authorName: repo.authorName,
                authorEmail: repo.authorEmail
            )
            markRepositoryMutated(repoID: repoID)
            if let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.commitSHA = result.newCommitSHA
                repos[currentIndex].gitState.lastSyncDate = Date()
                saveRepos()
                clearCommitHistoryCache(for: repoID)
            }

            detectChanges(repoID: repoID)
            await loadBranches(repoID: repoID)
            await loadConflictSession(repoID: repoID)
        } catch {
            await loadConflictSession(repoID: repoID)
            showError(error)
        }
    }

    func mergeWithRemote(repoID: UUID) async {
        guard let repo = repo(id: repoID), repo.isCloned, !isDemoMode else { return }
        let branch = repo.gitState.branch.isEmpty ? "main" : repo.gitState.branch
        let credentials = authPayload(for: repo)
        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Merging with remote...")
        defer { isSyncing = false; syncingRepoID = nil }

        do {
            let serialized = try serializedRepository(repoID: repoID)
            let execution = try await serialized.withLease { repository in
                guard repository.hasGitDirectory else { throw LocalGitError.notCloned }
                try await repository.fetchRemote(pat: credentials)
                let result = try await repository.mergeBranch(
                    name: "origin/\(branch)",
                    authorName: repo.authorName,
                    authorEmail: repo.authorEmail
                )
                var pushErrorMessage: String?
                if result.kind != .upToDate {
                    do {
                        try await repository.pushCurrentBranch(pat: credentials)
                    } catch {
                        pushErrorMessage = error.localizedDescription
                    }
                }
                return MergePushExecution(result: result, pushErrorMessage: pushErrorMessage)
            }

            markRepositoryMutated(repoID: repoID)
            if execution.result.kind != .upToDate, let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.commitSHA = execution.result.newCommitSHA
                repos[currentIndex].gitState.lastSyncDate = Date()
                saveRepos()
                clearCommitHistoryCache(for: repoID)
            }
            if let detail = execution.pushErrorMessage {
                let message = String(localized: "Your merge is saved on this device, but the push failed: \(detail) Pull to bring in the latest changes, then push again.")
                setPullOutcome(repoID: repoID, kind: .failed, message: message)
                showError(message: message)
            } else {
                setPullOutcome(
                    repoID: repoID,
                    kind: execution.result.kind == .upToDate ? .upToDate : .fastForwarded,
                    message: execution.result.kind == .upToDate
                        ? String(localized: "Already up to date")
                        : String(localized: "Merged and pushed successfully")
                )
            }
            detectChanges(repoID: repoID)
            await loadBranches(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            if execution.pushErrorMessage == nil, conflictSessionByRepo[repoID]?.isActive != true {
                recordReviewSuccess()
                requestReviewIfNeeded(.userSync)
            }
        } catch LocalGitError.mergeConflictsDetected {
            markRepositoryMutated(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            detectChanges(repoID: repoID)
            setPullOutcome(
                repoID: repoID,
                kind: .diverged,
                message: String(localized: "Merge has conflicts — tap a conflicted file to resolve")
            )
        } catch {
            showError(error)
        }
    }

    func revertCommit(repoID: UUID, oid: String, message: String = "") async {
        guard let repo = repo(id: repoID), repo.isCloned, !isDemoMode else { return }
        guard let url = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(url)
        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Reverting commit...")
        defer { isSyncing = false; syncingRepoID = nil }

        do {
            DebugLogger.shared.info("revert", "Reverting commit", detail: "OID: \(oid)")
            let result = try await gitService.revertCommit(
                oid: oid,
                message: message,
                authorName: repo.authorName,
                authorEmail: repo.authorEmail
            )
            markRepositoryMutated(repoID: repoID)

            switch result.kind {
            case .reverted:
                if let newCommitSHA = result.newCommitSHA,
                   let currentIndex = repoIndex(id: repoID) {
                    repos[currentIndex].gitState.commitSHA = newCommitSHA
                    repos[currentIndex].gitState.lastSyncDate = Date()
                    saveRepos()
                    clearCommitHistoryCache(for: repoID)
                }
                syncProgress = String(localized: "Revert complete")
                DebugLogger.shared.info("revert", "Commit revert complete", detail: "new SHA: \(result.newCommitSHA ?? "nil")")
            case .conflicts:
                syncProgress = String(localized: "Revert has conflicts")
                DebugLogger.shared.warning("revert", "Commit revert produced conflicts", detail: "OID: \(oid)")
            }

            detectChanges(repoID: repoID)
            await loadConflictSession(repoID: repoID)
        } catch {
            await loadConflictSession(repoID: repoID)
            showError(error, category: "revert")
        }
    }

    /// Finishes the merge in progress. The two-parent merge commit is always
    /// created first and kept locally. With `push`, the remote is fetched and
    /// any commits that arrived during the resolution are merged in before the
    /// push; only genuinely new conflicts ask the user for input again.
    func completeMerge(repoID: UUID, message: String = "", push: Bool = true) async {
        guard let repo = repo(id: repoID), repo.isCloned, !isDemoMode else { return }
        let commitMessage = message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? String(localized: "Merge branch")
            : message
        let credentials = authPayload(for: repo)
        let branch = repo.gitState.branch.isEmpty ? "main" : repo.gitState.branch
        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Finalizing merge...")
        defer { isSyncing = false; syncingRepoID = nil }

        do {
            let serialized = try serializedRepository(repoID: repoID)
            let execution = try await serialized.withLease { repository in
                guard repository.hasGitDirectory else { throw LocalGitError.notCloned }
                let result = try await repository.completeMerge(
                    message: commitMessage,
                    authorName: repo.authorName,
                    authorEmail: repo.authorEmail
                )
                guard push else {
                    return FinalizeMergePushExecution(
                        result: result, headSHA: result.newCommitSHA, pushErrorMessage: nil,
                        integratedRemote: false, hasNewConflicts: false, pushed: false
                    )
                }
                var headSHA = result.newCommitSHA
                var integrated = false
                var pushErrorMessage: String?
                do {
                    // The remote may have moved while the conflicts were being
                    // resolved. Fetch, then merge only what is new.
                    try await repository.fetchRemote(pat: credentials)
                    let merged = try await repository.mergeBranch(
                        name: "origin/\(branch)",
                        authorName: repo.authorName,
                        authorEmail: repo.authorEmail
                    )
                    if merged.kind != .upToDate {
                        integrated = true
                        headSHA = merged.newCommitSHA
                    }
                } catch LocalGitError.mergeConflictsDetected {
                    return FinalizeMergePushExecution(
                        result: result, headSHA: headSHA, pushErrorMessage: nil,
                        integratedRemote: false, hasNewConflicts: true, pushed: false
                    )
                } catch LocalGitError.branchNotFound {
                    // No remote-tracking branch yet: nothing to integrate.
                } catch {
                    // Offline or a failed fetch: still try the push below,
                    // which reports its own error.
                }
                do {
                    try await repository.pushCurrentBranch(pat: credentials)
                } catch {
                    pushErrorMessage = error.localizedDescription
                }
                return FinalizeMergePushExecution(
                    result: result, headSHA: headSHA, pushErrorMessage: pushErrorMessage,
                    integratedRemote: integrated, hasNewConflicts: false, pushed: pushErrorMessage == nil
                )
            }

            markRepositoryMutated(repoID: repoID)
            if let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.commitSHA = execution.headSHA
                repos[currentIndex].gitState.lastSyncDate = Date()
                saveRepos()
                clearCommitHistoryCache(for: repoID)
            }
            if let detail = execution.pushErrorMessage {
                let message = String(localized: "Your merge is saved on this device, but the push failed: \(detail) Pull to bring in the latest changes, then push again.")
                setPullOutcome(repoID: repoID, kind: .failed, message: message)
                showError(message: message)
            } else if execution.hasNewConflicts {
                setPullOutcome(
                    repoID: repoID,
                    kind: .diverged,
                    message: String(localized: "Your merge is saved. The remote changed meanwhile and has new conflicts — tap a conflicted file to resolve")
                )
            } else if !execution.pushed {
                setPullOutcome(
                    repoID: repoID,
                    kind: .fastForwarded,
                    message: String(localized: "Merge saved on this device. Push when you're ready.")
                )
            } else {
                setPullOutcome(
                    repoID: repoID,
                    kind: .fastForwarded,
                    message: execution.integratedRemote
                        ? String(localized: "Merge resolved, new remote changes merged and pushed")
                        : String(localized: "Merge resolved and pushed successfully")
                )
            }
            detectChanges(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            if execution.pushErrorMessage == nil, conflictSessionByRepo[repoID]?.isActive != true {
                recordReviewSuccess()
                requestReviewIfNeeded(.conflictResolved)
            }
        } catch {
            await loadConflictSession(repoID: repoID)
            showError(error)
        }
    }

    func abortMerge(repoID: UUID) async {
        guard let _ = repoIndex(id: repoID), repo(id: repoID)?.isCloned == true else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Aborting merge...")

        do {
            try await gitService.abortMerge()
            // The previous merge's conflict instruction no longer describes
            // the worktree. The vault status still shows any divergence.
            pullOutcomeByRepo.removeValue(forKey: repoID)
            clearCommitHistoryCache(for: repoID)
            detectChanges(repoID: repoID)
            await loadConflictSession(repoID: repoID)
        } catch {
            await loadConflictSession(repoID: repoID)
            showError(error)
        }

        isSyncing = false
        syncingRepoID = nil
    }

    func markRepositoryMutated(repoID: UUID) {
        repoMutationGeneration[repoID, default: 0] += 1
    }

    func withCheckoutMutation<T>(repoID: UUID, operation: () async throws -> T) async rethrows -> T {
        markRepositoryMutated(repoID: repoID)
        defer { markRepositoryMutated(repoID: repoID) }
        return try await operation()
    }

    private func stagedStatusKind(from workTreeStatus: GitFileStatusKind) -> GitFileStatusKind {
        workTreeStatus == .untracked ? .added : workTreeStatus
    }

    private func unstagedStatusKind(from indexStatus: GitFileStatusKind) -> GitFileStatusKind {
        indexStatus == .added ? .untracked : indexStatus
    }

    private func optimisticallyStageStatusEntry(repoID: UUID, path: String) {
        guard var entries = statusEntriesByRepo[repoID],
              let entryIndex = entries.firstIndex(where: { $0.path == path }) else { return }

        let entry = entries[entryIndex]
        let indexStatus = entry.workTreeStatus.map(stagedStatusKind(from:)) ?? entry.indexStatus
        entries[entryIndex] = GitStatusEntry(
            path: entry.path,
            indexStatus: indexStatus,
            workTreeStatus: nil,
            oldPath: entry.oldPath
        )
        statusEntriesByRepo[repoID] = entries
        changeCounts[repoID] = entries.count
        diffByRepo[repoID] = .empty
    }

    private func optimisticallyStageAllStatusEntries(repoID: UUID) {
        guard let currentEntries = statusEntriesByRepo[repoID] else { return }
        let entries = currentEntries.map { entry in
            GitStatusEntry(
                path: entry.path,
                indexStatus: entry.workTreeStatus.map(stagedStatusKind(from:)) ?? entry.indexStatus,
                workTreeStatus: nil,
                oldPath: entry.oldPath
            )
        }
        statusEntriesByRepo[repoID] = entries
        changeCounts[repoID] = entries.count
        diffByRepo[repoID] = .empty
    }

    private func optimisticallyUnstageStatusEntry(repoID: UUID, path: String) {
        guard var entries = statusEntriesByRepo[repoID],
              let entryIndex = entries.firstIndex(where: { $0.path == path }) else { return }

        let entry = entries[entryIndex]
        let workTreeStatus: GitFileStatusKind?
        if entry.indexStatus == .added {
            workTreeStatus = .untracked
        } else {
            workTreeStatus = entry.workTreeStatus ?? entry.indexStatus.map(unstagedStatusKind(from:))
        }
        if let workTreeStatus {
            entries[entryIndex] = GitStatusEntry(
                path: entry.path,
                indexStatus: nil,
                workTreeStatus: workTreeStatus,
                oldPath: entry.oldPath
            )
        } else {
            entries.remove(at: entryIndex)
        }
        statusEntriesByRepo[repoID] = entries
        changeCounts[repoID] = entries.count
        diffByRepo[repoID] = .empty
    }

    func stageFile(repoID: UUID, path: String, oldPath: String? = nil) async {
        await stageFile(repoID: repoID, path: path, oldPath: oldPath, lfsAutoTrack: false, promptForLFS: true)
    }

    private func stageFile(
        repoID: UUID,
        path: String,
        oldPath: String?,
        lfsAutoTrack: Bool,
        promptForLFS: Bool
    ) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        do {
            if promptForLFS {
                let candidates = try await gitService.lfsAutoTrackingCandidates(paths: [path])
                if !candidates.isEmpty {
                    pendingLFSAutoTrackingConfirmation = LFSAutoTrackingConfirmationRequest(
                        repoID: repoID,
                        action: .stageFile(path: path, oldPath: oldPath),
                        candidates: candidates
                    )
                    return
                }
            }

            let startedAt = Date()
            try await gitService.stage(path: path, oldPath: oldPath, lfsAutoTrack: lfsAutoTrack)
            markRepositoryMutated(repoID: repoID)
            optimisticallyStageStatusEntry(repoID: repoID, path: path)
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed > 2 {
                DebugLogger.shared.info(
                    "stage",
                    "Stage file was slow",
                    detail: "\(path): \(String(format: "%.1f", elapsed))s"
                )
            }
            detectChanges(repoID: repoID)
        } catch {
            showError(error)
        }
    }

    func stageAllChanges(repoID: UUID) async {
        await stageAllChanges(repoID: repoID, lfsAutoTrack: false, promptForLFS: true)
    }

    private func stageAllChanges(repoID: UUID, lfsAutoTrack: Bool, promptForLFS: Bool) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        do {
            if promptForLFS {
                // Only inspect currently changed files. Scanning the whole vault here
                // is expensive for media-heavy Obsidian repos and can make Stage All
                // feel frozen even when most large assets are clean.
                let candidatePaths = statusEntriesByRepo[repoID]?.map(\.path) ?? []
                let candidates = try await gitService.lfsAutoTrackingCandidates(paths: candidatePaths)
                if !candidates.isEmpty {
                    pendingLFSAutoTrackingConfirmation = LFSAutoTrackingConfirmationRequest(
                        repoID: repoID,
                        action: .stageAll,
                        candidates: candidates
                    )
                    return
                }
            }

            let startedAt = Date()
            try await gitService.stageAll(lfsAutoTrack: lfsAutoTrack)
            markRepositoryMutated(repoID: repoID)
            optimisticallyStageAllStatusEntries(repoID: repoID)
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed > 2 {
                DebugLogger.shared.info(
                    "stage",
                    "Stage all was slow",
                    detail: "\(String(format: "%.1f", elapsed))s"
                )
            }
            detectChanges(repoID: repoID)
        } catch {
            showError(error)
        }
    }

    func confirmPendingLFSAutoTracking(useLFS: Bool) async {
        guard let request = pendingLFSAutoTrackingConfirmation else { return }
        pendingLFSAutoTrackingConfirmation = nil
        guard useLFS else { return }

        switch request.action {
        case .stageFile(let path, let oldPath):
            await stageFile(repoID: request.repoID, path: path, oldPath: oldPath, lfsAutoTrack: true, promptForLFS: false)
        case .stageAll:
            await stageAllChanges(repoID: request.repoID, lfsAutoTrack: true, promptForLFS: false)
        }
    }

    func unstageFile(repoID: UUID, path: String, oldPath: String? = nil) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        do {
            let startedAt = Date()
            try await gitService.unstage(path: path, oldPath: oldPath)
            markRepositoryMutated(repoID: repoID)
            optimisticallyUnstageStatusEntry(repoID: repoID, path: path)
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed > 2 {
                DebugLogger.shared.info(
                    "stage",
                    "Unstage file was slow",
                    detail: "\(path): \(String(format: "%.1f", elapsed))s"
                )
            }
            detectChanges(repoID: repoID)
        } catch {
            showError(error)
        }
    }

    func discardAllFileChanges(repoID: UUID) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription, category: "revert")
            return
        }

        do {
            DebugLogger.shared.info("revert", "Reverting all file changes")
            try await withCheckoutMutation(repoID: repoID) {
                try await gitService.discardAllChanges()
            }
            detectChanges(repoID: repoID)
            DebugLogger.shared.info("revert", "Revert all complete")
        } catch {
            showError(error, category: "revert")
        }
    }

    func discardFileChanges(repoID: UUID, path: String) async {
        guard let repo = repo(id: repoID), repo.isCloned else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription, category: "revert")
            return
        }

        do {
            DebugLogger.shared.info("revert", "Reverting file changes", detail: path)
            try await withCheckoutMutation(repoID: repoID) {
                try await gitService.discardChanges(path: path)
            }
            detectChanges(repoID: repoID)
            DebugLogger.shared.info("revert", "File revert complete", detail: path)
        } catch {
            showError(error, category: "revert")
        }
    }

    // MARK: - Git Operations (libgit2)

    private func prepareMissingObsidianConnection(for repo: RepoConfig) throws {
        guard repo.isCloned, repo.authMethod == .gitHubPAT,
              hasLocalRepositoryAccess(repoID: repo.id) else { return }
        let remote = GitRemoteURL.cloneURLString(from: repo.repoURL) ?? repo.repoURL
        guard ObsidianCredentialHandoff.isGitHubHTTPS(remote) else { return }
        let vault = try requireVaultURL(for: repo.id)
        let metadata = vault.appendingPathComponent(ObsidianCredentialHandoff.directory + "/connection.json")
        guard !FileManager.default.fileExists(atPath: metadata.path) else { return }
        try obsidianCredentialHandoff.prepare(vaultURL: vault, repoID: repo.id, remoteURL: remote)
    }

    /// Handles only the companion's fixed protocol. Callback URLs contain no
    /// credentials or caller-selected destination; results stay in the vault.
    func handleObsidianConnection(_ url: URL) {
        // /connect releases an encrypted credential, so it never runs straight
        // from a URL: the user must confirm it first.
        if url.scheme == "syncmd", url.host == "obsidian", url.path == "/connect" {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
            let items = components.queryItems ?? []
            guard Set(items.map(\.name)).count == items.count else { return }
            let params = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
            guard let id = params["repoID"].flatMap(UUID.init(uuidString:)),
                  let vaultName = params["vault"], !vaultName.isEmpty, vaultName.count <= 255,
                  let repo = repo(id: id) else { return }
            pendingObsidianConnection = PendingObsidianConnection(url: url, repoName: repo.displayName, vaultName: vaultName)
            return
        }
        performObsidianConnection(url)
    }

    func approvePendingObsidianConnection() {
        guard let pending = pendingObsidianConnection else { return }
        pendingObsidianConnection = nil
        performObsidianConnection(pending.url)
    }

    func declinePendingObsidianConnection() {
        pendingObsidianConnection = nil
    }

    private func performObsidianConnection(_ url: URL) {
        guard url.scheme == "syncmd", url.host == "obsidian", ["/connect", "/prepare"].contains(url.path),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let items = components.queryItems ?? []
        guard Set(items.map(\.name)).count == items.count else { return }
        let params = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        guard let id = params["repoID"].flatMap(UUID.init(uuidString:)),
              let vaultName = params["vault"], !vaultName.isEmpty, vaultName.count <= 255 else { return }
        var requestID = params["requestID"] ?? ""
        guard url.path == "/prepare" || UUID(uuidString: requestID) != nil else { return }
        var status = "error"
        do {
            guard let repo = repo(id: id), repo.isCloned, repo.authMethod == .gitHubPAT,
                  hasLocalRepositoryAccess(repoID: id) else {
                throw ObsidianCredentialHandoff.HandoffError.invalidRequest
            }
            // A repo tied to another account must never fall back to the active
            // account's token when its own account has been signed out.
            let token: String
            if let login = repo.gitHubAccountLogin, !login.isEmpty {
                guard let saved = gitHubToken(for: login), !saved.isEmpty else {
                    throw ObsidianCredentialHandoff.HandoffError.invalidRequest
                }
                token = saved
            } else {
                guard isSignedIn, !pat.isEmpty else { throw ObsidianCredentialHandoff.HandoffError.invalidRequest }
                token = pat
            }
            let remote = GitRemoteURL.cloneURLString(from: repo.repoURL) ?? repo.repoURL
            if url.path == "/prepare" {
                let request = try obsidianCredentialHandoff.prepare(vaultURL: try requireVaultURL(for: id), repoID: id, remoteURL: remote)
                requestID = request.requestID
                status = "prepared"
            } else {
                try obsidianCredentialHandoff.respond(vaultURL: try requireVaultURL(for: id), repoID: id,
                                                  requestID: requestID, remoteURL: remote,
                                                  username: "x-access-token", token: token,
                                                  authorName: repo.authorName, authorEmail: repo.authorEmail)
                status = "ready"
            }
        } catch {
            // Keep raw transport/key/JSON errors out of persisted logs and URLs.
            showError(message: String(localized: "Obsidian could not connect. Check that this repository is signed in and its connection request has not expired."), category: "obsidian")
        }
        var callback = URLComponents()
        callback.scheme = "obsidian"
        callback.host = "gitsync-connect"
        callback.queryItems = [URLQueryItem(name: "vault", value: vaultName),
                               URLQueryItem(name: "requestID", value: requestID),
                               URLQueryItem(name: "status", value: status)]
        #if DEBUG
        obsidianCallbackDebugStatus = status
        #endif
        if let callbackURL = callback.url { UIApplication.shared.open(callbackURL) }
    }

    func clone(repoID: UUID) async {
        guard let idx = repoIndex(id: repoID) else {
            showError(message: String(localized: "Repository not found"))
            return
        }

        let requestedBranch = repos[idx].branch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !requestedBranch.isEmpty, let issue = GitBranchName.validationMessage(requestedBranch) {
            showError(message: issue)
            return
        }

        let possibleCloneURLs: [URL] = [vaultURL(for: repoID)].compactMap { $0 } + (
            repos[idx].customVaultBookmarkData == nil
                ? resolvedDefaultSaveURL.map { [$0.appendingPathComponent(repos[idx].vaultFolderName, isDirectory: true)] } ?? []
                : []
        )
        guard !isRemovingGitTracking,
              !possibleCloneURLs.contains(where: Self.isGitTrackingRemovalInProgress(at:)) else {
            showError(message: String(localized: "Git tracking is being removed. Wait for the backup to finish before cloning."))
            return
        }
        if possibleCloneURLs.contains(where: { Self.detachedGitTrackingRoots.contains(Self.canonicalFilePath(for: $0)) }) {
            do {
                let latest = try repoPersistenceStore.loadStrict(from: persistedReposURL)
                guard latest.contains(where: { $0.id == repoID }) else {
                    showError(message: String(localized: "This repository connection was removed. Add it again before cloning. Your files have been preserved."))
                    return
                }
            } catch {
                showError(message: String(localized: "Repository settings could not be checked. Your files have been preserved."))
                return
            }
        }

        guard !repos[idx].isExternalLocalRepository else {
            showError(message: String(localized: "This is a user-owned folder. Reconnect it or restore its Git metadata instead of cloning over its files."))
            return
        }
        guard hasLocalRepositoryAccess(repoID: repoID) else {
            showError(message: String(localized: "Access to the chosen clone location is unavailable. Reconnect it before cloning."))
            return
        }

        if isOffline && !isDemoMode {
            showToast(TideToastItem(
                kind: .error,
                title: String(localized: "You're offline"),
                detail: String(localized: "Connect to clone \(repos[idx].displayName)."),
                action: nil
            ))
            return
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Preparing to clone...")

        if isDemoMode {
            syncProgress = String(localized: "Cloning repository...")
            try? await Task.sleep(for: .seconds(1.5))
            syncProgress = String(localized: "Clone complete! (%lld files)", defaultValue: "Clone complete! (4 files)")
            try? await Task.sleep(for: .seconds(1))
            isSyncing = false
            syncingRepoID = nil
            return
        }

        do {
            let fm = FileManager.default

            // If the user configured a default save location after this repo
            // was first added, adopt it now so the (re-)clone lands in the
            // chosen folder instead of the in-app Documents directory.
            if repos[idx].customVaultBookmarkData == nil,
               let defaultBookmark = defaultSaveLocationBookmarkData {
                let previousConfig = repos[idx]
                let staleVaultDir = repos[idx].defaultVaultURL
                repos[idx].customVaultBookmarkData = defaultBookmark
                repos[idx].customLocationIsParent = true
                resolveVaultBookmark(for: repoID)
                guard hasLocalRepositoryAccess(repoID: repoID) else {
                    repos[idx] = previousConfig
                    clearCustomLocation(for: repoID)
                    throw FolderPublicationError.bookmarkUnavailable
                }
                _ = try requireVaultURL(for: repoID)
                guard saveRepos() else {
                    repos[idx] = previousConfig
                    clearCustomLocation(for: repoID)
                    throw FolderPublicationError.unavailable(String(localized: "The chosen clone location could not be saved. Existing files have been preserved."))
                }
                if fm.fileExists(atPath: staleVaultDir.path),
                   cloneTargetConflict(staleVaultDir, repoID: repoID, anchor: Self.appDocumentsDirectory) == nil {
                    try folderPublication.validateImportAvailability(at: staleVaultDir)
                    try? fm.removeItem(at: staleVaultDir)
                }
            }

            let repo = repos[idx]
            guard hasLocalRepositoryAccess(repoID: repoID) else { throw FolderPublicationError.bookmarkUnavailable }
            let vaultDir = try requireVaultURL(for: repoID)
            try folderPublication.validateImportAvailability(at: vaultDir)

            obsidianCredentialHandoff.invalidate(repoID: repoID)

            // Remove existing vault directory — git clone needs a clean target.
            // Never delete outside the vault's parent, another vault's working
            // copy, a different repository that happens to share the name, or
            // an intact working copy of this same repository (issue #50).
            switch cloneTargetAssessment(vaultDir, repoID: repoID) {
            case .conflict(let conflict):
                throw FolderPublicationError.unavailable(conflict)
            case .existingWorkingCopy:
                try await reconnectExistingWorkingCopy(repoID: repoID, at: vaultDir)
                try? await Task.sleep(for: .seconds(1))
                isSyncing = false
                syncingRepoID = nil
                return
            case .replaceable:
                break
            }
            if fm.fileExists(atPath: vaultDir.path) {
                try fm.removeItem(at: vaultDir)
            }

            // Ensure parent directory exists (git clone creates the target dir itself)
            let parentDir = vaultDir.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            // Build a clone-friendly URL. Preserve custom remotes exactly;
            // only expand the historical GitHub owner/repo shorthand.
            let cloneURL = GitRemoteURL.cloneURLString(from: repo.repoURL) ?? repo.repoURL

            let gitService = gitRepositoryFactory(vaultDir)

            syncProgress = String(localized: "Cloning repository...")
            DebugLogger.shared.info("clone", "Starting clone", detail: cloneURL)
            beginSyncActivity(repoID: repoID, kind: .clone)
            let clonePayload = authPayload(for: repo)
            cloneInFlightRepoIDs.insert(repoID)
            defer { cloneInFlightRepoIDs.remove(repoID) }
            let result = try await runCancellableThrowing {
                try await gitService.clone(remoteURL: cloneURL, pat: clonePayload, branch: requestedBranch.isEmpty ? nil : requestedBranch)
            }
            finishSyncActivity(repoID: repoID, success: true)
            didSyncSuccessfully(repoID: repoID)
            if !isDemoMode { AppMilestoneRecorder.shared.recordInForeground(.firstRepo, "cloned") }

            // No credential is written here. The companion can request an
            // encrypted, one-time import when this folder is opened as a vault.
            if let current = self.repo(id: repoID), current.repoURL == repo.repoURL,
               current.authMethod == .gitHubPAT,
               ObsidianCredentialHandoff.isGitHubHTTPS(cloneURL) {
                do {
                    try obsidianCredentialHandoff.prepare(vaultURL: vaultDir, repoID: repoID, remoteURL: cloneURL)
                } catch {
                    showError(message: String(localized: "Clone completed, but the Obsidian connection could not be prepared."), category: "obsidian")
                }
            }

            // Update only the still-present repository. The main actor may
            // process a deletion or settings edit while clone is suspended.
            if let currentIndex = repoIndex(id: repoID) {
                if repos[currentIndex].branch.isEmpty {
                    repos[currentIndex].branch = result.branch
                }
                repos[currentIndex].gitState = GitState(
                    commitSHA: result.commitSHA,
                    treeSHA: "",
                    branch: result.branch,
                    blobSHAs: [:],
                    lastSyncDate: Date()
                )
                saveRepos()
                assistInventoryChangeHandler?()
            }
            clearCommitHistoryCache(for: repoID)
            detectChanges(repoID: repoID)
            syncProgress = String(localized: "Clone complete! (\(result.fileCount) files)")
            DebugLogger.shared.info("clone", "Clone complete", detail: "\(result.fileCount) files, branch: \(result.branch)")
            if let lfsWarning = result.lfsWarning {
                showError(message: lfsWarning, category: "lfs")
            }
            if let lfsTrustError = result.lfsTrustError {
                _ = handleSSHHostKeyTrustIfNeeded(
                    LocalGitError.sshHostKeyTrustRequired(lfsTrustError),
                    repoID: repoID,
                    operation: .hydrateLFS
                )
            }


        } catch is CancellationError {
            finishSyncActivity(repoID: repoID, success: false)
            syncProgress = String(localized: "Cancelled")
        } catch {
            finishSyncActivity(repoID: repoID, success: false)
            if !handleSSHHostKeyTrustIfNeeded(error, repoID: repoID, operation: .clone) {
                showError(error, category: "clone")
            }
        }

        try? await Task.sleep(for: .seconds(1))
        isSyncing = false
        syncingRepoID = nil
    }

    /// Maps a post-update attention to the progress line and banner outcome.
    func applyPostUpdateAttention(repoID: UUID, attention: PullPostUpdateAttention) {
        let outcomeKind: PullOutcomeKind
        switch attention {
        case .checkoutIncomplete:
            syncProgress = String(localized: "Pull updated Git, but working tree checkout needs attention")
            outcomeKind = .checkoutIncomplete
        case .workingTreeNotUpdated:
            syncProgress = String(localized: "Some files weren't updated by the last pull")
            outcomeKind = .workingTreeBehind
        case .localEditsKept:
            syncProgress = String(localized: "Pull complete!")
            outcomeKind = .checkoutIncomplete
        case .lfsHydrationBlockedByLocalChanges, .lfsHydrationFailed,
             .lfsAuthenticationOrTrustRequired, .cancelledAfterUpdate:
            syncProgress = String(localized: "Pull updated Git, but Git LFS needs attention")
            outcomeKind = .lfsHydrationBlocked
        }
        setPullOutcome(
            repoID: repoID,
            kind: outcomeKind,
            message: attention.localizedDescription
        )
    }

    /// "Finish Update": check out the files an earlier update left behind HEAD,
    /// keeping anything changed on this device (issue #130).
    @discardableResult
    func finishPendingCheckout(repoID: UUID) async -> Bool {
        guard repoIndex(id: repoID) != nil, !isDemoMode else { return false }
        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Finishing update...")
        defer { isSyncing = false; syncingRepoID = nil }
        do {
            let serialized = try serializedRepository(repoID: repoID)
            let completion = try await serialized.withLease { repository in
                try await repository.finishPendingCheckout()
            }
            markRepositoryMutated(repoID: repoID)
            if !completion.remainingStalePaths.isEmpty {
                let message = completion.remainingStalePaths.count == 1
                    ? String(localized: "1 file still couldn't be updated. Close other apps that may be editing the vault and try again.")
                    : String(localized: "\(completion.remainingStalePaths.count) files still couldn't be updated. Close other apps that may be editing the vault and try again.")
                setPullOutcome(repoID: repoID, kind: .workingTreeBehind, message: message)
            } else if !completion.keptLocalPaths.isEmpty {
                setPullOutcome(
                    repoID: repoID,
                    kind: .checkoutIncomplete,
                    message: (completion.restoredPaths.count == 1
                        ? String(localized: "Updated 1 file.")
                        : String(localized: "Updated \(completion.restoredPaths.count) files.")) + " "
                        + PullPostUpdateAttention.keptLocalSentence(completion.keptLocalPaths)
                )
            } else {
                setPullOutcome(
                    repoID: repoID,
                    kind: .fastForwarded,
                    message: completion.restoredPaths.count == 1
                        ? String(localized: "Updated 1 file to the latest version.")
                        : String(localized: "Updated \(completion.restoredPaths.count) files to the latest version.")
                )
            }
            syncProgress = String(localized: "Update finished")
            detectChanges(repoID: repoID)
            return completion.remainingStalePaths.isEmpty
        } catch {
            setPullOutcome(repoID: repoID, kind: .failed, message: error.localizedDescription)
            showError(error, category: "pull")
            return false
        }
    }

    @discardableResult
    func pull(
        repoID: UUID,
        showsProgressDelay: Bool = true,
        cancellationFeedback: PullCancellationFeedback = .silent
    ) async -> Bool {
        // Preserve the legacy foreground contract: a completed classification
        // (including a safe attention state) returns true so existing sheets can
        // dismiss. Headless callers consume the precise `pullOnly` result.
        switch await pullOnly(
            repoID: repoID,
            showsProgressDelay: showsProgressDelay,
            cancellationFeedback: cancellationFeedback
        ) {
        case .updated, .updatedWithAttention, .upToDate, .blockedByLocalChanges, .diverged, .remoteBranchMissing:
            return true
        case .wrongBranch, .authenticationOrTrustRequired, .unavailable, .cancelled, .failed:
            return false
        }
    }

    /// UI-independent, typed, pull-only execution seam for foreground, App
    /// Intents, and future Premium triggers.
    @discardableResult
    func pullOnly(
        repoID: UUID,
        showsProgressDelay: Bool = true,
        cancellationFeedback: PullCancellationFeedback = .silent
    ) async -> RepositoryPullResult {
        // SwiftUI owns refresh tasks and may cancel them before they begin.
        // Do not clear existing outcomes or start Git work for a stale refresh.
        guard !Task.isCancelled else { return .cancelled }
        guard let idx = repoIndex(id: repoID) else {
            let message = String(localized: "Repository not found")
            showError(message: message)
            return .unavailable(message: message)
        }
        if queueIfOffline(repoID: repoID, operation: .pull) {
            return .unavailable(message: String(localized: "You're offline. This vault will check for changes when you're back online."))
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Checking for updates...")
        pullOutcomeByRepo.removeValue(forKey: repoID)
        defer {
            isSyncing = false
            syncingRepoID = nil
        }

        if Task.isCancelled {
            return cancellationFeedback == .warning ? presentPullCancellation(repoID: repoID) : .cancelled
        }

        if isDemoMode {
            if showsProgressDelay { try? await Task.sleep(for: .seconds(1)) }
            guard !Task.isCancelled else { return .cancelled }
            syncProgress = String(localized: "Already up to date!")
            guard let currentIndex = repoIndex(id: repoID) else {
                return .unavailable(message: String(localized: "Repository not found"))
            }
            repos[currentIndex].gitState.lastSyncDate = Date()
            saveRepos()
            return .upToDate(
                branch: repos[currentIndex].gitState.branch,
                commitSHA: repos[currentIndex].gitState.commitSHA
            )
        }

        let repo = repos[idx]
        guard let vaultDir = vaultURLForOperation(for: repoID) else {
            return .unavailable(message: (vaultAccessErrors[repoID] ?? .unavailableFolder).localizedDescription)
        }
        let gitService = gitRepositoryFactory(vaultDir)
        DebugLogger.shared.info("pull", "Starting pull", detail: "branch: \(repo.branch)", repo: repo.displayName)
        // The runner may fast-forward the checkout. Invalidate any status scan
        // that began before fetch/checkout starts; successful updates advance it
        // again below after the working copy is coherent.
        markRepositoryMutated(repoID: repoID)
        beginSyncActivity(repoID: repoID, kind: .pull)
        #if DEBUG
        // e2e (.argent/e2e/issue543-*.yaml): make a pull fail with the error alert.
        if ProcessInfo.processInfo.arguments.contains("-UITestPullFails") {
            finishSyncActivity(repoID: repoID, success: false)
            let message = String(localized: "Pull failed (test failure).")
            showError(message: message)
            return .failed(message: message)
        }
        #endif
        let previousSHA = repo.gitState.commitSHA
        let pullCredentials = authPayload(for: repo)
        let result = await runCancellable {
            await RepositoryPullRunner().run(
                repository: gitService,
                credentials: pullCredentials
            )
        }
        switch result {
        case .wrongBranch, .authenticationOrTrustRequired, .unavailable, .cancelled, .failed:
            finishSyncActivity(repoID: repoID, success: false)
        default:
            finishSyncActivity(repoID: repoID, success: true)
        }
        didFinishPull(repoID: repoID, result: result, previousSHA: previousSHA)
        if result.completedWithoutAttention { clearBackgroundSyncWarning(repoID: repoID, after: .pull) }

        switch result {
        case .updated(_, let commitSHA):
            markRepositoryMutated(repoID: repoID)
            if let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.commitSHA = commitSHA
                repos[currentIndex].gitState.lastSyncDate = Date()
                saveRepos()
            }
            clearCommitHistoryCache(for: repoID)
            syncProgress = String(localized: "Pull complete!")
            setPullOutcome(repoID: repoID, kind: .fastForwarded, message: String(localized: "Pulled latest changes (fast-forward)"))
            requestReviewIfNeeded(.userSync)

        case .updatedWithAttention(_, let commitSHA, let attention):
            markRepositoryMutated(repoID: repoID)
            if let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.commitSHA = commitSHA
                saveRepos()
            }
            clearCommitHistoryCache(for: repoID)
            applyPostUpdateAttention(repoID: repoID, attention: attention)

        case .upToDate:
            syncProgress = String(localized: "Already up to date!")
            setPullOutcome(repoID: repoID, kind: .upToDate, message: String(localized: "Already up to date"))
            requestReviewIfNeeded(.userSync)

        case .blockedByLocalChanges:
            syncProgress = String(localized: "Pull blocked by local changes")
            setPullOutcome(repoID: repoID, kind: .blockedByLocalChanges, message: String(localized: "Local edits detected. Commit, stash, or discard changes before pulling."))

        case .diverged:
            syncProgress = String(localized: "Pull requires merge")
            setPullOutcome(repoID: repoID, kind: .diverged, message: String(localized: "Local and remote have diverged. Merge support is required to continue."))

        case .remoteBranchMissing(let branch):
            syncProgress = String(localized: "Remote branch missing")
            setPullOutcome(repoID: repoID, kind: .remoteBranchMissing, message: String(localized: "Remote branch '\(branch)' was not found."))

        case .wrongBranch(let expected, let actual):
            let message = String(localized: "Expected branch '\(expected)', but '\(actual)' is checked out.")
            setPullOutcome(repoID: repoID, kind: .failed, message: message)
            showError(message: message, category: "pull")

        case .authenticationOrTrustRequired(let message, let trustError):
            if let trustError {
                _ = handleSSHHostKeyTrustIfNeeded(
                    LocalGitError.sshHostKeyTrustRequired(trustError),
                    repoID: repoID,
                    operation: .pull
                )
            }
            setPullOutcome(repoID: repoID, kind: .failed, message: message)
            if trustError == nil {
                if isGitHubTokenVault(repo), Self.isAuthenticationFailure(message) {
                    markAuthExpired(repoIDs: [repoID])
                } else {
                    showError(message: message, category: "pull")
                }
            }

        case .cancelled:
            // Stale/lifecycle refreshes preserve main's quiet contract. An explicit
            // foreground request can surface a warning, never an error or retry.
            if cancellationFeedback == .warning {
                _ = presentPullCancellation(repoID: repoID)
            } else {
                syncProgress = String(localized: "Cancelled")
            }

        case .unavailable(let message), .failed(let message):
            setPullOutcome(repoID: repoID, kind: .failed, message: message)
            showError(message: message, category: "pull")
        }

        // The mutation generation was advanced before the runner began. Always
        // schedule a fresh scan so blocked, failed, and no-op results cannot
        // leave an older in-flight scan as the last published status.
        detectChanges(repoID: repoID)
        if showsProgressDelay && result != .cancelled { try? await Task.sleep(for: .seconds(1)) }
        return result
    }

    private func presentPullCancellation(repoID: UUID) -> RepositoryPullResult {
        syncProgress = String(localized: "Pull interrupted")
        setPullOutcome(repoID: repoID, kind: .cancelled, message: RepositoryPullResult.cancellationMessage)
        return .cancelled
    }

    /// UI-independent, typed push-only execution seam for foreground, App
    /// Intents, and the x-callback-url handler. Stages all local changes,
    /// commits, and pushes as one serialized repository operation. Soft
    /// outcomes (including `noChanges`) ride the typed result; this never
    /// shows errors or prompts.
    @discardableResult
    func pushOnly(repoID: UUID, message: String? = nil) async -> RepositoryPushResult {
        guard let repo = repo(id: repoID) else {
            return .failed(message: String(localized: "Repository not found"))
        }
        if queueIfOffline(repoID: repoID, operation: .push) {
            return .blocked(message: String(localized: "You're offline. Changes will push when you're back online."))
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Committing and pushing...")
        defer {
            isSyncing = false
            syncingRepoID = nil
        }

        if isDemoMode {
            let fakeSHA = String(
                UUID().uuidString
                    .replacingOccurrences(of: "-", with: "")
                    .prefix(40)
                    .lowercased()
            )
            if let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.commitSHA = fakeSHA
                repos[currentIndex].gitState.lastSyncDate = Date()
                saveRepos()
            }
            syncProgress = String(localized: "Push complete!")
            return .pushed(commitSHA: fakeSHA)
        }

        let serialized: SerializedGitRepository
        do {
            serialized = try serializedRepository(repoID: repoID)
        } catch {
            return .failed(message: error.localizedDescription)
        }

        // The runner stages and mutates the index and HEAD. Invalidate any
        // status scan that began before staging starts; success advances the
        // published state again below after the working copy is coherent.
        markRepositoryMutated(repoID: repoID)
        beginSyncActivity(repoID: repoID, kind: .commitAndPush)
        let pushCredentials = authPayload(for: repo)
        let result = await runCancellable {
            await RepositoryPushRunner().run(
                serialized: serialized,
                repo: repo,
                credentials: pushCredentials,
                message: message
            )
        }
        finishSyncActivity(repoID: repoID, success: result.didPush || result == .noChanges)
        classifyPushResult(repoID: repoID, result: result)

        if let commitSHA = result.finalLocalCommitSHA {
            if let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.commitSHA = commitSHA
                if result.didPush { repos[currentIndex].gitState.lastSyncDate = Date() }
                saveRepos()
            }
            clearCommitHistoryCache(for: repoID)
            if result.didPush { syncProgress = String(localized: "Push complete!") }
        }

        detectChanges(repoID: repoID)
        if result.didPush { requestReviewIfNeeded(.userSync) }
        return result
    }

    /// UI-independent pull-then-push sync seam for App Intents and the
    /// x-callback-url handler. The configured branch guard, pull, staging,
    /// commit, and push all run under one repository lease.
    @discardableResult
    func syncRepository(repoID: UUID, message: String? = nil) async -> RepositorySyncResult {
        guard let repo = repo(id: repoID) else {
            return RepositorySyncResult(
                outcome: .failed(message: String(localized: "Repository not found")),
                pull: nil,
                push: nil,
                message: String(localized: "Repository not found")
            )
        }
        if queueIfOffline(repoID: repoID, operation: .sync) {
            let message = String(localized: "You're offline. This vault will sync when you're back online.")
            return RepositorySyncResult(outcome: .blocked, pull: nil, push: nil, message: message)
        }
        if isDemoMode {
            let fakeSHA = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(40)).lowercased()
            if let index = repoIndex(id: repoID) {
                repos[index].gitState.commitSHA = fakeSHA
                repos[index].gitState.lastSyncDate = Date()
                saveRepos()
            }
            return .init(
                outcome: .synced,
                pull: .upToDate(branch: repo.branch, commitSHA: fakeSHA),
                push: .pushed(commitSHA: fakeSHA),
                message: String(localized: "Sync complete")
            )
        }
        let serialized: SerializedGitRepository
        do { serialized = try serializedRepository(repoID: repoID) }
        catch {
            return RepositorySyncResult(
                outcome: .failed(message: error.localizedDescription),
                pull: nil,
                push: nil,
                message: error.localizedDescription
            )
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Checking for updates...")
        defer { isSyncing = false; syncingRepoID = nil }
        markRepositoryMutated(repoID: repoID)
        beginSyncActivity(repoID: repoID, kind: .sync)
        let previousSHA = repo.gitState.commitSHA
        let syncCredentials = authPayload(for: repo)
        let result = await runCancellable {
            await RepositoryReconciliationRunner().run(
                serialized: serialized,
                repo: repo,
                credentials: syncCredentials,
                expectedBranch: repo.branch,
                allowsPull: true,
                allowsPush: true,
                message: message
            )
        }
        switch result.outcome {
        case .upToDate, .pulled, .pushed, .pulledAndPushed:
            finishSyncActivity(repoID: repoID, success: true)
        default:
            finishSyncActivity(repoID: repoID, success: false)
        }
        if let push = result.push, push.didPush || result.pull == nil {
            classifyPushResult(repoID: repoID, result: push)
        } else if let pull = result.pull {
            didFinishPull(repoID: repoID, result: pull, previousSHA: previousSHA)
            if let push = result.push { classifyPushResult(repoID: repoID, result: push) }
        }
        switch result.outcome {
        case .upToDate, .pulled, .pushed, .pulledAndPushed:
            // Pull and push both finished, so nothing is left unpublished.
            clearBackgroundSyncWarning(repoID: repoID, after: .pull)
            clearBackgroundSyncWarning(repoID: repoID, after: .push)
        default:
            break
        }
        if let sha = result.finalLocalCommitSHA, !sha.isEmpty, let index = repoIndex(id: repoID) {
            repos[index].gitState.commitSHA = sha
            if result.outcome == .upToDate || result.didTransferData {
                repos[index].gitState.lastSyncDate = Date()
            }
            saveRepos()
            clearCommitHistoryCache(for: repoID)
        }
        detectChanges(repoID: repoID)
        switch result.outcome {
        case .upToDate, .pulled, .pushed, .pulledAndPushed:
            requestReviewIfNeeded(.userSync)
        default:
            break
        }
        return Self.syncResult(from: result)
    }

    private static func syncResult(from result: RepositoryReconciliationResult) -> RepositorySyncResult {
        let pull = result.pull
        let push = result.push
        switch result.outcome {
        case .pushed, .pulledAndPushed:
            return .init(outcome: .synced, pull: pull, push: push, message: String(localized: "Sync complete"))
        case .pulled, .upToDate:
            return .init(outcome: .pushSkipped, pull: pull, push: push, message: String(localized: "Synced — no local changes"))
        case .blocked:
            if case .commitSavedNotPushed(_, let localizedDescription, let trustError) = push, let trustError {
                return .init(
                    outcome: .authenticationOrTrustRequired(message: localizedDescription, trustError: trustError),
                    pull: pull, push: push, message: localizedDescription
                )
            }
            return .init(
                outcome: .blocked,
                pull: pull,
                push: push,
                message: result.message ?? String(localized: "Sync needs attention")
            )
        case .authenticationOrTrustRequired:
            let trustError: GitLFSSSHHostKeyTrustError?
            if case .authenticationOrTrustRequired(_, let value) = push { trustError = value }
            else if case .authenticationOrTrustRequired(_, let value) = pull { trustError = value }
            else { trustError = nil }
            let localizedDescription = result.message ?? String(localized: "Authentication or trust needs attention.")
            return .init(
                outcome: .authenticationOrTrustRequired(message: localizedDescription, trustError: trustError),
                pull: pull, push: push, message: localizedDescription
            )
        case .failed:
            let message = result.message ?? String(localized: "Sync failed")
            return .init(outcome: .failed(message: message), pull: pull, push: push, message: message)
        }
    }

    @discardableResult
    func pullWithRebase(repoID: UUID, showsProgressDelay: Bool = true) async -> Bool {
        guard let repo = repo(id: repoID) else {
            showError(message: String(localized: "Repository not found"))
            return false
        }
        fetchResultByRepo[repoID] = nil
        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Checking for updates...")
        defer { isSyncing = false; syncingRepoID = nil }

        if isDemoMode {
            if showsProgressDelay { try? await Task.sleep(for: .seconds(1)) }
            if let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.lastSyncDate = Date()
                saveRepos()
            }
            return true
        }
        pullOutcomeByRepo.removeValue(forKey: repoID)
        let credentials = authPayload(for: repo)
        do {
            let serialized = try serializedRepository(repoID: repoID)
            let execution = try await serialized.withLease { repository in
                guard repository.hasGitDirectory else { throw LocalGitError.notCloned }
                let plan = try await repository.pullPlan(pat: credentials)
                switch plan.action {
                case .fastForward:
                    return RebasePullExecution(plan: plan, result: try await repository.pullFastForward(branch: plan.branch, pat: credentials))
                case .diverged:
                    return RebasePullExecution(plan: plan, result: try await repository.pullRebase(
                        branch: plan.branch, pat: credentials,
                        authorName: repo.authorName, authorEmail: repo.authorEmail))
                case .upToDate, .blockedByLocalChanges, .remoteBranchMissing:
                    return RebasePullExecution(plan: plan, result: nil)
                }
            }
            let plan = execution.plan
            if plan.action == .upToDate || plan.action == .blockedByLocalChanges,
               let pending = plan.pendingCheckout, pending.needsFinishing {
                applyPostUpdateAttention(repoID: repoID, attention: .workingTreeNotUpdated(pending))
                return false
            }
            switch plan.action {
            case .upToDate:
                setPullOutcome(repoID: repoID, kind: .upToDate, message: String(localized: "Already up to date"))
                return true
            case .blockedByLocalChanges:
                setPullOutcome(repoID: repoID, kind: .blockedByLocalChanges, message: String(localized: "Local edits detected. Commit, stash, or discard changes before rebasing."))
                return false
            case .remoteBranchMissing:
                setPullOutcome(repoID: repoID, kind: .remoteBranchMissing, message: String(localized: "Remote branch '\(plan.branch)' was not found."))
                return false
            case .fastForward, .diverged:
                guard let result = execution.result else { return false }
                markRepositoryMutated(repoID: repoID)
                if result.updated, let currentIndex = repoIndex(id: repoID) {
                    repos[currentIndex].gitState.commitSHA = result.newCommitSHA
                    repos[currentIndex].gitState.lastSyncDate = Date()
                    saveRepos()
                    clearCommitHistoryCache(for: repoID)
                }
                if let attention = result.attention {
                    applyPostUpdateAttention(repoID: repoID, attention: attention)
                } else {
                    setPullOutcome(
                        repoID: repoID,
                        kind: result.updated ? (plan.action == .diverged ? .rebased : .fastForwarded) : .upToDate,
                        message: result.updated
                            ? (plan.action == .diverged
                                ? String(localized: "Rebased local commits onto origin/\(plan.branch)")
                                : String(localized: "Pulled latest changes (fast-forward)"))
                            : String(localized: "Already up to date")
                    )
                }
                detectChanges(repoID: repoID)
                await loadBranches(repoID: repoID)
                recordReviewSuccess()
                requestReviewIfNeeded(.userSync)
                if showsProgressDelay { try? await Task.sleep(for: .seconds(1)) }
                return true
            }
        } catch LocalGitError.rebaseConflictsDetected {
            markRepositoryMutated(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            detectChanges(repoID: repoID)
            setPullOutcome(repoID: repoID, kind: .rebaseConflicts, message: String(localized: "Rebase has conflicts — resolve them, then continue rebase"))
        } catch {
            setPullOutcome(repoID: repoID, kind: .failed, message: error.localizedDescription)
            showError(error, category: "rebase")
        }
        if showsProgressDelay { try? await Task.sleep(for: .seconds(1)) }
        return false
    }

    func continueRebase(repoID: UUID) async {
        guard let repo = repo(id: repoID), repo.isCloned, !isDemoMode else { return }
        guard let url = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(url)
        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Continuing rebase...")
        defer { isSyncing = false; syncingRepoID = nil }

        do {
            let result = try await withCheckoutMutation(repoID: repoID) {
                try await gitService.continueRebase(
                    pat: authPayload(for: repo),
                    authorName: repo.authorName,
                    authorEmail: repo.authorEmail
                )
            }
            if let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.commitSHA = result.newCommitSHA
                repos[currentIndex].gitState.lastSyncDate = Date()
                saveRepos()
                clearCommitHistoryCache(for: repoID)
            }
            detectChanges(repoID: repoID)
            await loadBranches(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            syncProgress = String(localized: "Rebase complete!")
            setPullOutcome(
                repoID: repoID,
                kind: .rebased,
                message: String(localized: "Rebase completed successfully")
            )
        } catch LocalGitError.rebaseConflictsDetected {
            await loadConflictSession(repoID: repoID)
            detectChanges(repoID: repoID)
            setPullOutcome(
                repoID: repoID,
                kind: .rebaseConflicts,
                message: String(localized: "Rebase has more conflicts — resolve them, then continue rebase")
            )
        } catch {
            await loadConflictSession(repoID: repoID)
            showError(error, category: "rebase")
        }
    }

    func abortRebase(repoID: UUID) async {
        guard let _ = repoIndex(id: repoID), repo(id: repoID)?.isCloned == true else { return }
        if isDemoMode { return }

        guard let vaultDir = vaultURLForOperation(for: repoID) else { return }
        let gitService = gitRepositoryFactory(vaultDir)

        guard gitService.hasGitDirectory else {
            showError(message: LocalGitError.notCloned.localizedDescription)
            return
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Aborting rebase...")

        do {
            try await withCheckoutMutation(repoID: repoID) {
                try await gitService.abortRebase()
            }
            clearCommitHistoryCache(for: repoID)
            detectChanges(repoID: repoID)
            await loadConflictSession(repoID: repoID)
            setPullOutcome(
                repoID: repoID,
                kind: .diverged,
                message: String(localized: "Rebase aborted. Local and remote still diverge.")
            )
        } catch {
            await loadConflictSession(repoID: repoID)
            showError(error, category: "rebase")
        }

        isSyncing = false
        syncingRepoID = nil
    }

    @discardableResult
    func pushCurrentBranch(repoID: UUID) async -> Bool {
        guard let repo = repo(id: repoID), repo.isCloned else { return false }
        if isDemoMode {
            syncProgress = String(localized: "Push complete!")
            if let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.lastSyncDate = Date()
                saveRepos()
            }
            syncStateByRepo[repoID] = .upToDate
            return true
        }

        if queueIfOffline(repoID: repoID, operation: .push) { return false }
        let credentials = authPayload(for: repo)
        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Pushing committed changes...")
        defer { isSyncing = false; syncingRepoID = nil }
        beginSyncActivity(repoID: repoID, kind: .push)

        do {
            let serialized = try serializedRepository(repoID: repoID)
            let info = try await runCancellableThrowing {
                try await serialized.withLease { repository in
                    guard repository.hasGitDirectory else { throw LocalGitError.notCloned }
                    try await repository.pushCurrentBranch(pat: credentials)
                    return try? await repository.repoInfo()
                }
            }
            let sentCommits = syncActivity?.commitsToSend ?? 1
            finishSyncActivity(repoID: repoID, success: true)

            if let currentIndex = repoIndex(id: repoID) {
                if let info {
                    repos[currentIndex].gitState.branch = info.branch
                    repos[currentIndex].gitState.commitSHA = info.commitSHA
                    changeCounts[repoID] = info.changeCount
                    statusEntriesByRepo[repoID] = info.statusEntries
                    syncStateByRepo[repoID] = info.syncState
                }
                repos[currentIndex].gitState.lastSyncDate = Date()
                saveRepos()
                clearCommitHistoryCache(for: repoID)
            }
            detectChanges(repoID: repoID)
            await loadBranches(repoID: repoID)
            syncProgress = String(localized: "Push complete!")
            didFinishPush(repoID: repoID, commitSHA: info?.commitSHA ?? repo.gitState.commitSHA, commits: sentCommits)
            requestReviewIfNeeded(.userSync)
            return true
        } catch is CancellationError {
            finishSyncActivity(repoID: repoID, success: false)
            syncProgress = String(localized: "Cancelled")
            return false
        } catch {
            finishSyncActivity(repoID: repoID, success: false)
            if !handleSSHHostKeyTrustIfNeeded(error, repoID: repoID, operation: .pushCurrentBranch) {
                showError(error, category: "push")
            }
            return false
        }
    }

    @discardableResult
    func push(repoID: UUID, message: String, pushAfter: Bool = true) async -> Bool {
        guard let repo = repo(id: repoID) else {
            showError(message: String(localized: "Repository not found"))
            return false
        }

        // If we're in the middle of a merge, "Commit & Push" really means
        // "complete the merge and push the merge commit". commitAndPush
        // would otherwise fail with "nothing to commit" when the conflict
        // resolution left the tree identical to HEAD — and even when it
        // didn't, we'd lose the two-parent merge topology.
        if let session = conflictSessionByRepo[repoID] {
            if session.kind == .merge {
                await completeMerge(repoID: repoID, message: message, push: pushAfter)
                return conflictSessionByRepo[repoID]?.isActive == false
                    && pullOutcomeByRepo[repoID]?.kind != .failed
            }
            if session.kind == .rebase {
                await continueRebase(repoID: repoID)
                return conflictSessionByRepo[repoID]?.isActive == false
            }
        }

        if isOffline && !isDemoMode {
            return await commitOfflineAndQueue(repoID: repoID, message: message)
        }

        isSyncing = true
        syncingRepoID = repoID
        syncProgress = String(localized: "Preparing changes...")
        defer { isSyncing = false; syncingRepoID = nil }

        if isDemoMode {
            syncProgress = String(localized: "Committing and pushing...")
            try? await Task.sleep(for: .seconds(1.5))
            guard let currentIndex = repoIndex(id: repoID) else { return false }
            repos[currentIndex].gitState.commitSHA = UUID().uuidString
                .replacingOccurrences(of: "-", with: "")
                .prefix(40)
                .lowercased()
            repos[currentIndex].gitState.lastSyncDate = Date()
            saveRepos()
            changeCounts[repoID] = 0
            syncProgress = String(localized: "Push complete!")
            try? await Task.sleep(for: .seconds(1))
            return true
        }

        do {
            let gitService = gitRepositoryFactory(try requireVaultURL(for: repoID))
            guard gitService.hasGitDirectory else { throw LocalGitError.notCloned }
            let commitMsg = message.isEmpty ? String(localized: "Update from GitSync.md") : message

            syncProgress = String(localized: "Committing and pushing...")
            DebugLogger.shared.info("push", "Starting commit & push", detail: "message: \(commitMsg)", repo: repo.displayName)
            beginSyncActivity(repoID: repoID, kind: .commitAndPush)
            let pushCredentials = authPayload(for: repo)
            let result = try await runCancellableThrowing {
                try await gitService.commitAndPush(
                    message: commitMsg,
                    authorName: repo.authorName,
                    authorEmail: repo.authorEmail,
                    pat: pushCredentials
                )
            }
            let sentCommits = syncActivity?.commitsToSend ?? 1
            finishSyncActivity(repoID: repoID, success: true)

            if let currentIndex = repoIndex(id: repoID) {
                repos[currentIndex].gitState.commitSHA = result.commitSHA
                repos[currentIndex].gitState.lastSyncDate = Date()
                saveRepos()
                clearCommitHistoryCache(for: repoID)
            }
            detectChanges(repoID: repoID)
            syncProgress = String(localized: "Push complete!")
            DebugLogger.shared.info("push", "Push complete", detail: "SHA: \(result.commitSHA)", repo: repo.displayName)
            didFinishPush(repoID: repoID, commitSHA: result.commitSHA, commits: sentCommits)
            requestReviewIfNeeded(.userSync)

            try? await Task.sleep(for: .seconds(1))
            return true
        } catch {
            finishSyncActivity(repoID: repoID, success: false)
            if let saved = error as? LocalCommitSavedNotPushedError {
                // The commit exists locally even though publication failed.
                if let currentIndex = repoIndex(id: repoID) {
                    repos[currentIndex].gitState.commitSHA = saved.commitSHA
                    saveRepos()
                }
                clearCommitHistoryCache(for: repoID)
                detectChanges(repoID: repoID)
            }
            if error is CancellationError {
                syncProgress = String(localized: "Cancelled")
            } else if !handleSSHHostKeyTrustIfNeeded(error, repoID: repoID, operation: .pushCommit(message: message)) {
                showError(error, category: "push")
            }
        }

        try? await Task.sleep(for: .seconds(1))
        return false
    }

    // MARK: - Review Prompt

    /// Queues `moment` for the rating prompt when the policy allows it. Only
    /// work the person started from the app's UI (`ReviewPromptContext`)
    /// qualifies; the prompt itself waits in `ContentView` for a clear screen.
    func requestReviewIfNeeded(_ moment: ReviewPromptMoment) {
        guard ReviewPromptContext.isUserStarted || moment == .backgroundSummaryDismissed,
              !isDemoMode,
              callbackNavigateToRepoID == nil, callbackResult == nil,
              reviewPromptPolicy.isEligible() else { return }
        pendingReviewMoment = moment
        reviewPromptRequestID &+= 1
    }

    /// Counts a successful sync toward the rating prompt. Never prompts by
    /// itself, so background runs count without showing anything.
    func recordReviewSuccess() {
        guard !isDemoMode else { return }
        reviewPromptPolicy.recordSuccess()
    }

    /// The rating prompt must not cover an x-callback run, its result banner,
    /// a toast (Undo push), an error alert, onboarding, or work in progress.
    /// `ContentView` also checks for presented sheets and the foreground.
    var canPresentReviewPrompt: Bool {
        pendingReviewMoment != nil
            && !isDemoMode
            && callbackNavigateToRepoID == nil && callbackResult == nil
            && currentToast == nil
            && !showError
            && pendingSSHHostKeyTrustRequest == nil
            && pendingLFSAutoTrackingConfirmation == nil
            && !isSyncing && !isSyncingAllVaults
            && !isBackgroundSyncing
            && (hasCompletedOnboarding || !repos.isEmpty)
            && reviewPromptPolicy.isEligible()
    }

    func markReviewRequested() {
        pendingReviewMoment = nil
        reviewPromptPolicy.markPrompted()
    }

    // MARK: - Repo Management

    /// `true` when cloning `name` into `parent` would land on another vault's
    /// folder or on anything already on disk.
    func isVaultFolderInUse(_ name: String, in parent: URL = AppState.appDocumentsDirectory) -> Bool {
        let candidate = parent.appendingPathComponent(name, isDirectory: true)
        let path = Self.canonicalFilePath(for: candidate).lowercased()
        if repos.contains(where: { repo in
            guard let url = vaultURL(for: repo.id) else {
                // An unavailable registered folder cannot be proven distinct.
                return repo.vaultFolderName.caseInsensitiveCompare(name) == .orderedSame
            }
            return Self.canonicalFilePath(for: url).lowercased() == path
        }) {
            return true
        }
        let scoped = parent.startAccessingSecurityScopedResource()
        defer { if scoped { parent.stopAccessingSecurityScopedResource() } }
        return FileManager.default.fileExists(atPath: candidate.path)
    }

    /// "notes", or "notes-2", "notes-3", … when the folder is already in use.
    func availableVaultFolderName(_ base: String, in parent: URL = AppState.appDocumentsDirectory) -> String {
        VaultFolderName.unique(base) { isVaultFolderInUse($0, in: parent) }
    }

    /// Adopts an intact working copy of this vault's own remote that `clone`
    /// found at its target, instead of deleting it (issue #50). Only HEAD and
    /// branch are read; no file, ref or index is written.
    private func reconnectExistingWorkingCopy(repoID: UUID, at vaultDir: URL) async throws {
        syncProgress = String(localized: "Reconnecting the existing working copy...")
        let info = try await gitRepositoryFactory(vaultDir).repoInfo()
        guard !info.commitSHA.isEmpty else {
            throw FolderPublicationError.unavailable(cloneTargetConflict(vaultDir, repoID: repoID)
                ?? VaultAccessError.unavailableFolder.localizedDescription)
        }
        guard let index = repoIndex(id: repoID), vaultURL(for: repoID) == vaultDir else {
            throw FolderPublicationError.changedHistory
        }
        let previous = repos[index]
        if repos[index].branch.isEmpty { repos[index].branch = info.branch }
        repos[index].gitState.commitSHA = info.commitSHA
        repos[index].gitState.branch = info.branch
        guard saveRepos() else {
            repos[index] = previous
            throw FolderPublicationError.unavailable(String(localized: "The folder was found, but its access settings could not be saved."))
        }
        DebugLogger.shared.info("clone", "Reconnected existing working copy instead of re-cloning",
                                detail: "\(vaultDir.lastPathComponent) at \(info.commitSHA.prefix(7))")
        clearCommitHistoryCache(for: repoID)
        assistInventoryChangeHandler?()
        detectChanges(repoID: repoID)
        syncProgress = String(localized: "Reconnected the existing working copy. No files were deleted.")
        showToast(TideToastItem(kind: .info, title: String(localized: "Reconnected"),
                                detail: String(localized: "Reconnected the existing working copy. No files were deleted."),
                                action: nil))
    }

    /// What `clone` may do with an existing target folder.
    enum CloneTargetAssessment: Equatable {
        /// Missing, empty, or a partial clone of this vault's remote with no
        /// commits: safe to remove and clone into.
        case replaceable
        /// A working copy of this vault's own remote that has commits (issue
        /// #50). It may hold unpushed commits or edits, so it is reconnected,
        /// never deleted.
        case existingWorkingCopy
        /// Someone else's files, another vault's folder, or an unsafe path.
        case conflict(String)
    }

    /// Why `vaultDir` must not be deleted and re-cloned for `repoID`, or nil
    /// when it is safe. Only a missing/empty folder or a partial clone of the
    /// same remote (no commits yet) may be replaced. An intact working copy of
    /// the same remote is refused here; `clone` reconnects it instead.
    func cloneTargetConflict(_ vaultDir: URL, repoID: UUID, anchor: URL? = nil) -> String? {
        switch cloneTargetAssessment(vaultDir, repoID: repoID, anchor: anchor) {
        case .replaceable: return nil
        case .existingWorkingCopy:
            return String(localized: "“\(vaultDir.lastPathComponent)” already holds a working copy of this repository. Its files have been preserved.")
        case .conflict(let message): return message
        }
    }

    /// Says how to recover: the folder name can't change once a vault is
    /// added, so the way out is to add the vault again and pick its location.
    nonisolated static func cloneTargetOutsideLocationMessage(folderName: String, usesChosenLocation: Bool) -> String {
        usesChosenLocation
            ? String(localized: "GitSync.md couldn't confirm that the folder “\(folderName)” is inside the location you chose. Remove this vault, add it again and choose the location again under Clone To.")
            : String(localized: "The folder “\(folderName)” is outside this vault's location. Remove this vault and add it again with a different folder name.")
    }

    func cloneTargetAssessment(_ vaultDir: URL, repoID: UUID, anchor: URL? = nil) -> CloneTargetAssessment {
        switch cloneTargetConflictIgnoringOwnWorkingCopy(vaultDir, repoID: repoID, anchor: anchor) {
        case .some(let message): return .conflict(message)
        case .none:
            let gitDir = vaultDir.appendingPathComponent(".git", isDirectory: true)
            return Self.gitDirectoryHasCommits(gitDir) ? .existingWorkingCopy : .replaceable
        }
    }

    private func cloneTargetConflictIgnoringOwnWorkingCopy(_ vaultDir: URL, repoID: UUID, anchor: URL?) -> String? {
        let name = vaultDir.lastPathComponent
        let anchor = anchor ?? resolvedCustomURLs[repoID] ?? Self.appDocumentsDirectory
        let unsafe = Self.cloneTargetOutsideLocationMessage(
            folderName: name, usesChosenLocation: resolvedCustomURLs[repoID] != nil)
        func refuse() -> String {
            // Paths only, so a report of this error can be diagnosed (issue #85).
            DebugLogger.shared.warning("clone", "Clone target is outside its location",
                                       detail: "\(Self.canonicalFilePath(for: vaultDir)) not in \(Self.canonicalFilePath(for: anchor))")
            return unsafe
        }
        guard !vaultDir.pathComponents.contains(where: { $0 == "." || $0 == ".." }) else { return refuse() }
        if Self.canonicalFilePath(for: vaultDir) == Self.canonicalFilePath(for: anchor) {
            // Only a bookmark that is itself the working copy may equal its anchor.
            guard resolvedCustomURLs[repoID] != nil, repo(id: repoID)?.customLocationIsParent == false else { return refuse() }
        } else if !VaultFolderName.isContained(vaultDir, in: anchor) {
            return refuse()
        }

        let path = Self.canonicalFilePath(for: vaultDir).lowercased()
        if repos.contains(where: { other in
            guard other.id != repoID else { return false }
            guard let url = vaultURL(for: other.id) else {
                return other.vaultFolderName.caseInsensitiveCompare(name) == .orderedSame
            }
            return Self.canonicalFilePath(for: url).lowercased() == path
        }) {
            return String(localized: "Another vault already uses the folder “\(name)”. Its files have been preserved. Remove this vault and add it again with a different folder name.")
        }

        // Only replace what is provably this vault's: a missing or empty folder,
        // or a working copy (possibly a partial clone) of this vault's own
        // remote. Plain folders, local-only repos and other repositories hold
        // someone's files, so they are kept and the clone is refused.
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: vaultDir.path, isDirectory: &isDirectory) else { return nil }
        let occupied = String(localized: "The folder “\(name)” already contains files that aren't this vault's repository. They have been preserved. Remove this vault and add it again with a different folder name.")
        guard isDirectory.boolValue,
              let entries = try? fm.contentsOfDirectory(atPath: vaultDir.path) else { return occupied }
        let contents = entries.filter { $0 != ".DS_Store" }
        if contents.isEmpty { return nil }

        let gitDir = vaultDir.appendingPathComponent(".git", isDirectory: true)
        guard let config = try? String(contentsOf: gitDir.appendingPathComponent("config"), encoding: .utf8) else {
            return occupied
        }
        let remotes = Self.remoteURLs(inGitConfig: config)
        if remotes.isEmpty {
            // A clone interrupted before libgit2 wrote the remote leaves only an
            // empty `.git`. A local repository with files or commits is kept.
            return contents == [".git"] && !Self.gitDirectoryHasCommits(gitDir) ? nil : occupied
        }
        guard let repo = repo(id: repoID) else { return occupied }
        let expected = Self.remoteIdentity(GitRemoteURL.cloneURLString(from: repo.repoURL) ?? repo.repoURL)
        if remotes.contains(where: { Self.remoteIdentity($0) == expected }) {
            // libgit2 writes branch refs before checking out files, so a partial
            // clone without commits holds only `.git`. Anything else beside it
            // was put there by someone and is kept. A working copy with commits
            // is classified by `cloneTargetAssessment` and never deleted.
            return contents == [".git"] || Self.gitDirectoryHasCommits(gitDir) ? nil : occupied
        }
        return String(localized: "“\(name)” already holds a different Git repository. Its files have been preserved. Remove this vault and add it again with a different folder name.")
    }

    /// Whether a folder's origin is the vault's remote, in any URL form. A
    /// local-only vault (no remote) only matches a folder without one.
    nonisolated static func isSameRemote(_ folderRemote: String?, _ vaultRemote: String) -> Bool {
        let folder = folderRemote?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let vault = vaultRemote.trimmingCharacters(in: .whitespacesAndNewlines)
        if folder.isEmpty || vault.isEmpty { return folder.isEmpty && vault.isEmpty }
        return remoteIdentity(folder) == remoteIdentity(GitRemoteURL.cloneURLString(from: vault) ?? vault)
    }

    /// `url = …` values from a Git config file (remote URLs).
    nonisolated static func remoteURLs(inGitConfig text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("url"), let eq = trimmed.firstIndex(of: "="),
                  trimmed[trimmed.index(trimmed.startIndex, offsetBy: 3)..<eq].allSatisfy(\.isWhitespace) else { return nil }
            let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
    }

    /// Host plus repository path, so the HTTPS, SSH and scp-style forms of one
    /// repository (with or without a username, `.git` or trailing slash) match.
    nonisolated static func remoteIdentity(_ remote: String) -> String {
        guard let parsed = GitRemoteURL.parse(remote) else {
            var value = remote.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while value.hasSuffix("/") { value.removeLast() }
            if value.hasSuffix(".git") { value.removeLast(4) }
            return value
        }
        var path = parsed.pathComponents.map { $0.lowercased() }
        if let last = path.last, last.hasSuffix(".git") { path[path.count - 1] = String(last.dropLast(4)) }
        return ([(parsed.host ?? "").lowercased()] + path).joined(separator: "/")
    }

    /// Whether a `.git` directory has any branch or packed ref (i.e. commits).
    nonisolated private static func gitDirectoryHasCommits(_ gitDir: URL) -> Bool {
        let fm = FileManager.default
        if let packed = try? String(contentsOf: gitDir.appendingPathComponent("packed-refs"), encoding: .utf8),
           packed.split(whereSeparator: \.isNewline).contains(where: { !$0.hasPrefix("#") }) {
            return true
        }
        let heads = gitDir.appendingPathComponent("refs/heads", isDirectory: true)
        guard let enumerator = fm.enumerator(at: heads, includingPropertiesForKeys: [.isRegularFileKey]) else { return false }
        for case let url as URL in enumerator where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            return true
        }
        return false
    }

    func addRepo(_ config: RepoConfig) {
        var config = config
        if config.gitHubAccountLogin?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           config.authMethod == .gitHubPAT,
           GitRemoteURL.parse(config.repoURL)?.isGitHub == true,
           !activeGitHubAccountLogin.isEmpty {
            config.gitHubAccountLogin = activeGitHubAccountLogin
        }
        repos.append(config)
        saveRepos()
        resolveVaultBookmark(for: config.id)
        assistInventoryChangeHandler?()
    }

    // MARK: - Publish a Local Folder

    /// Points a vault at a folder the user picked that already holds this
    /// vault's repository. Offered for every vault (issue #50): external
    /// folders that lost access, and app-cloned vaults whose folder moved or
    /// that show "Not Cloned" while their working copy is intact elsewhere.
    /// Only settings change; files, refs and the index are never written.
    func reconnectRepositoryFolder(repoID: UUID, url: URL) async throws {
        guard let existing = repo(id: repoID) else { throw FolderPublicationError.bookmarkUnavailable }
        let scoped = url.startAccessingSecurityScopedResource()
        var transferredScope = false
        defer { if scoped && !transferredScope { url.stopAccessingSecurityScopedResource() } }
        let homePath = Self.canonicalFilePath(for: URL(fileURLWithPath: NSHomeDirectory()))
        guard scoped || Self.canonicalFilePath(for: url).hasPrefix(homePath + "/") else { throw FolderPublicationError.bookmarkUnavailable }
        guard !repos.contains(where: { other in
            other.id != repoID && vaultURL(for: other.id).map { Self.canonicalFilePath(for: $0) == Self.canonicalFilePath(for: url) } == true
        }) else {
            throw FolderPublicationError.unavailable(String(localized: "This folder is already registered. Its existing settings have been preserved."))
        }
        let info = try await gitRepositoryFactory(url).repoInfo()
        guard !info.commitSHA.isEmpty, Self.isSameRemote(Self.readGitRemoteURL(at: url), existing.repoURL),
              let index = repoIndex(id: repoID), repos[index] == existing else { throw FolderPublicationError.changedHistory }
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        repos[index].customVaultBookmarkData = bookmark
        repos[index].customVaultRelativePath = nil
        repos[index].customLocationIsParent = false
        repos[index].vaultFolderName = url.lastPathComponent
        repos[index].gitState.commitSHA = info.commitSHA
        repos[index].gitState.branch = info.branch
        guard saveRepos() else { repos[index] = existing; throw FolderPublicationError.unavailable(String(localized: "The folder was found, but its access settings could not be saved.")) }
        // Release only the previous grant. `clearCustomLocation` would also
        // erase the bookmark just saved, losing the folder on relaunch.
        releaseVaultScope(for: repoID)
        vaultAccessErrors.removeValue(forKey: repoID)
        resolvedCustomURLs[repoID] = url
        if scoped { accessingSecurityScope.insert(repoID); transferredScope = true }
        detectChanges(repoID: repoID)
    }

    private func folderPublicationToken(id: UUID) throws -> String {
        guard !isDemoMode, let record = folderPublication.record(id: id),
              let token = gitHubToken(for: record.accountLogin), !token.isEmpty else {
            throw FolderPublicationError.accountMismatch
        }
        return token
    }

    func prepareFolderPublication(id: UUID, selectedPaths: Set<String>, authorName: String,
                                  authorEmail: String, message: String, accountLogin: String,
                                  repositoryName: String, repositoryIsPrivate: Bool? = nil) async throws {
        guard !isDemoMode, let token = gitHubToken(for: accountLogin), !token.isEmpty else {
            throw FolderPublicationError.accountMismatch
        }
        try await folderPublication.prepare(id: id, selectedPaths: selectedPaths, authorName: authorName,
            authorEmail: authorEmail, message: message, accountLogin: accountLogin,
            repositoryName: repositoryName, repositoryIsPrivate: repositoryIsPrivate, token: token)
    }

    func publishFolderPublication(id: UUID) async throws {
        try await folderPublication.publish(id: id, token: folderPublicationToken(id: id))
        try await registerFolderPublication(id: id)
    }

    func reconcileFolderPublicationRemote(id: UUID) async throws -> PublishedGitHubRepository {
        try await folderPublication.reconcileCreation(id: id, token: folderPublicationToken(id: id))
    }

    func adoptFolderPublicationRemote(id: UUID, remote: PublishedGitHubRepository) async throws {
        try await folderPublication.adoptRecoveredRepository(id: id, remote: remote, token: folderPublicationToken(id: id))
    }

    /// The workflow UUID is also the RepoConfig UUID, making registration after
    /// a crash idempotent. A picked folder always retains deletion protection.
    func registerFolderPublication(id: UUID) async throws {
        try await folderPublication.completeRegistration(id: id) { record, url in
            try await self.registerPublishedFolder(record, at: url)
        }
        if let repo = repo(id: id) {
            do {
                try prepareMissingObsidianConnection(for: repo)
            } catch {
                showError(message: String(localized: "Folder published, but the Obsidian connection could not be prepared. Reopen GitSync.md to retry."), category: "obsidian")
            }
        }
    }

    private func registerPublishedFolder(_ record: FolderPublicationRecord, at url: URL) async throws {
        let id = record.id
        guard let remote = record.remote, let commit = record.commitOID else {
            throw FolderPublicationError.changedHistory
        }
        if let existing = repo(id: id) {
            guard existing.repoURL == remote.cloneURL,
                  let existingURL = vaultURL(for: id),
                  Self.canonicalFilePath(for: existingURL) == Self.canonicalFilePath(for: url) else {
                throw FolderPublicationError.changedHistory
            }
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        var transferredScope = false
        defer { if scoped && !transferredScope { url.stopAccessingSecurityScopedResource() } }
        let homePath = Self.canonicalFilePath(for: URL(fileURLWithPath: NSHomeDirectory()))
        guard scoped || Self.canonicalFilePath(for: url).hasPrefix(homePath + "/") else {
            throw FolderPublicationError.bookmarkUnavailable
        }
        let info = try await gitRepositoryFactory(url).repoInfo()
        guard info.branch == "main", info.commitSHA == commit,
              Self.readGitRemoteURL(at: url) == remote.cloneURL else { throw FolderPublicationError.changedHistory }
        // Recheck after the asynchronous read: another registration may have
        // completed while this one waited for its repository lease.
        if let existing = repo(id: id) {
            guard existing.repoURL == remote.cloneURL,
                  let existingURL = vaultURL(for: id),
                  Self.canonicalFilePath(for: existingURL) == Self.canonicalFilePath(for: url) else {
                throw FolderPublicationError.changedHistory
            }
            return
        }
        guard !isRepoAlreadyTracked(atPath: url.path) else {
            throw FolderPublicationError.unavailable(String(localized: "This folder is already registered. Its existing settings have been preserved."))
        }
        var assist = RepoAssistSettings.disabled
        assist.excludedFromAutomaticSync = true
        let config = RepoConfig(id: id, repoURL: remote.cloneURL, branch: "main",
            authorName: record.authorName, authorEmail: record.authorEmail,
            vaultFolderName: record.folderName, customVaultBookmarkData: record.bookmarkData,
            customLocationIsParent: false, authMethod: .gitHubPAT, gitHubAccountLogin: record.accountLogin,
            gitState: GitState(commitSHA: commit, treeSHA: record.treeOID ?? "", branch: "main",
                blobSHAs: [:], lastSyncDate: Date()), assist: assist)
        repos.append(config)
        guard saveRepos() else {
            repos.removeAll { $0.id == id }
            throw FolderPublicationError.unavailable(String(localized: "The repository was published, but local settings could not be saved. Resume to finish adding it."))
        }
        resolvedCustomURLs[id] = url
        if scoped { accessingSecurityScope.insert(id); transferredScope = true }
        detectChanges(repoID: id)
        assistInventoryChangeHandler?()
    }

    /// Add a repository that already exists on the local filesystem.
    /// Reads git metadata from the `.git` directory and creates a RepoConfig
    /// that's immediately in "cloned" state — no network clone needed.
    func addLocalRepo(
        url: URL,
        bookmarkData: Data,
        authorName: String,
        authorEmail: String,
        relativePath: String? = nil
    ) async {
        // Resolve the bookmark and start security-scoped access. The bookmark
        // may point at the repository itself (single folder pick) or at a
        // user-granted parent folder whose scope covers every repository
        // discovered beneath it (repository scanning).
        var isStale = false
        guard let resolvedGrantURL = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            showError(message: String(localized: "Could not resolve folder bookmark."))
            return
        }

        guard resolvedGrantURL.startAccessingSecurityScopedResource() else {
            showError(message: String(localized: "Could not access the selected folder."))
            return
        }

        let repoURL = (relativePath.flatMap { $0.isEmpty ? nil : $0 })
            .map { resolvedGrantURL.appendingPathComponent($0, isDirectory: true) }
            ?? resolvedGrantURL

        // Treat reconnecting an already-tracked working copy as an idempotent
        // success. Overlapping discovery roots must never create two configs
        // for the same canonical filesystem path.
        guard !isRepoAlreadyTracked(atPath: repoURL.path) else {
            resolvedGrantURL.stopAccessingSecurityScopedResource()
            return
        }

        let gitService = gitRepositoryFactory(repoURL)

        guard gitService.hasGitDirectory else {
            resolvedGrantURL.stopAccessingSecurityScopedResource()
            showError(message: String(localized: "No .git directory found. Please select a folder that contains a git repository."))
            return
        }

        do {
            try folderPublication.validateImportAvailability(at: repoURL)
            let info = try await gitService.repoInfo()
            try folderPublication.validateImportAvailability(at: repoURL)

            // Try to read the remote URL from the git config
            let remoteURL = Self.readGitRemoteURL(at: repoURL) ?? ""

            let remoteInfo = GitRemoteURL.parse(remoteURL)
            let config = RepoConfig(
                repoURL: remoteURL,
                branch: info.branch,
                authorName: authorName,
                authorEmail: authorEmail,
                vaultFolderName: repoURL.lastPathComponent,
                customVaultBookmarkData: bookmarkData,
                customLocationIsParent: false,
                customVaultRelativePath: relativePath,
                authMethod: remoteInfo?.isGitHub == true && remoteInfo?.isSSH == false && isSignedIn ? .gitHubPAT : GitAuthMethod.none,
                authUsername: remoteInfo?.username ?? "",
                gitHubAccountLogin: remoteInfo?.isGitHub == true && remoteInfo?.isSSH == false && isSignedIn ? activeGitHubAccountLogin : nil,
                gitState: GitState(
                    commitSHA: info.commitSHA,
                    treeSHA: "",
                    branch: info.branch,
                    blobSHAs: [:],
                    lastSyncDate: Date()
                )
            )

            // Track resolved grant URL and security scope
            resolvedCustomURLs[config.id] = resolvedGrantURL
            accessingSecurityScope.insert(config.id)

            repos.append(config)
            saveRepos()
            detectChanges(repoID: config.id)
            assistInventoryChangeHandler?()
            AppMilestoneRecorder.shared.recordInForeground(.firstRepo, "linked")
            warnAboutSeparatePushAddress(of: config, at: repoURL)
        } catch {
            resolvedGrantURL.stopAccessingSecurityScopedResource()
            showError(message: String(localized: "Failed to read repository info: \(error.localizedDescription)"))
        }
    }

    /// An imported folder's Git configuration can push somewhere other than the
    /// address shown for the vault. Say so when it is added.
    private func warnAboutSeparatePushAddress(of repo: RepoConfig, at url: URL) {
        guard let pushURL = LocalGitService.readOriginPushURL(at: url), pushURL != repo.repoURL else { return }
        let shown = GitRemoteURL.redactingUserInfo(pushURL)
        if GitRemoteCredentials.none.scoped(to: repo.repoURL).mayPush(to: pushURL) {
            showError(message: String(localized: "“\(repo.displayName)” pushes to a separate address: \(shown). If you didn't set this up, check the repository's Git configuration before you push."))
        } else {
            showError(message: String(localized: "“\(repo.displayName)” is set up to push to another server: \(shown). GitSync.md won't push there unless you allow it in this vault's settings."))
        }
    }

    /// Whether a working copy at `path` is already tracked as a repository.
    /// Used to grey out discoveries the user has previously added.
    func isRepoAlreadyTracked(atPath path: String) -> Bool {
        let target = Self.canonicalFilePath(for: URL(fileURLWithPath: path))
        return repos.contains { repo in
            guard let url = vaultURL(for: repo.id) else { return false }
            return Self.canonicalFilePath(for: url) == target
        }
    }

    /// Reconnects a working copy found inside the app's own Documents
    /// directory (for example after a reinstall or backup restore that kept
    /// the folders but lost `repos.json`). No security-scoped bookmark is
    /// needed for app-container paths.
    func relinkManagedRepo(atURL url: URL, authorName: String, authorEmail: String) async {
        let documentsPath = Self.canonicalFilePath(for: Self.appDocumentsDirectory)
        let repoPath = Self.canonicalFilePath(for: url)
        guard repoPath.hasPrefix(documentsPath + "/") || repoPath == documentsPath else {
            showError(message: String(localized: "Only folders inside GitSync.md storage can be relinked without granting access."))
            return
        }

        // The discovery UI also deduplicates overlapping scan sources, but
        // enforce path uniqueness here so every caller is safe.
        guard !isRepoAlreadyTracked(atPath: repoPath) else { return }

        let gitService = gitRepositoryFactory(url)
        guard gitService.hasGitDirectory else {
            showError(message: String(localized: "No .git directory found in \(url.lastPathComponent)."))
            return
        }

        do {
            try folderPublication.validateImportAvailability(at: url)
            let info = try await gitService.repoInfo()
            try folderPublication.validateImportAvailability(at: url)
            let remoteURL = Self.readGitRemoteURL(at: url) ?? ""
            let remoteInfo = GitRemoteURL.parse(remoteURL)
            let relativePath = repoPath == documentsPath
                ? ""
                : String(repoPath.dropFirst(documentsPath.count + 1))

            let config = RepoConfig(
                repoURL: remoteURL,
                branch: info.branch,
                authorName: authorName,
                authorEmail: authorEmail,
                vaultFolderName: url.lastPathComponent,
                customVaultRelativePath: relativePath.isEmpty ? nil : relativePath,
                authMethod: remoteInfo?.isGitHub == true && remoteInfo?.isSSH == false && isSignedIn ? .gitHubPAT : GitAuthMethod.none,
                authUsername: remoteInfo?.username ?? "",
                gitHubAccountLogin: remoteInfo?.isGitHub == true && remoteInfo?.isSSH == false && isSignedIn ? activeGitHubAccountLogin : nil,
                gitState: GitState(
                    commitSHA: info.commitSHA,
                    treeSHA: "",
                    branch: info.branch,
                    blobSHAs: [:],
                    lastSyncDate: Date()
                )
            )

            repos.append(config)
            saveRepos()
            detectChanges(repoID: config.id)
            assistInventoryChangeHandler?()
            AppMilestoneRecorder.shared.recordInForeground(.firstRepo, "linked")
            warnAboutSeparatePushAddress(of: config, at: url)
        } catch {
            showError(message: String(localized: "Failed to read repository info: \(error.localizedDescription)"))
        }
    }

    /// Read the `origin` remote URL from a git repository's config.
    nonisolated static func readGitRemoteURL(at repoURL: URL) -> String? {
        if let origin = LocalGitService.readOriginURL(at: repoURL) { return origin }
        // Keep recovery of partial clones whose config exists before the
        // repository is fully initialized.
        let configURL = repoURL.appendingPathComponent(".git/config")
        guard let contents = try? String(contentsOf: configURL, encoding: .utf8) else { return nil }

        // Simple parser: find [remote "origin"] section, then the url = ... line
        let lines = contents.components(separatedBy: .newlines)
        var inOriginSection = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[remote \"origin\"]") {
                inOriginSection = true
                continue
            }
            if trimmed.hasPrefix("[") {
                inOriginSection = false
                continue
            }
            if inOriginSection && trimmed.hasPrefix("url") {
                let parts = trimmed.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    return parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return nil
    }

    // MARK: - Local Git tracking removal

    static func isGitTrackingRemovalInProgress(at url: URL) -> Bool {
        let path = canonicalFilePath(for: url)
        return gitTrackingRemovalRoots.contains { root in
            root == path || root.hasPrefix(path + "/") || path.hasPrefix(root + "/")
        }
    }

    func inspectGitTrackingRemoval(at url: URL) async throws -> GitTrackingRemovalPlan {
        try validateGitTrackingRemovalState()
        guard !Self.isGitTrackingRemovalInProgress(at: url) else { throw FolderPublicationError.busy }
        return try await folderPublication.withGitTrackingRemovalAvailability(at: url) {
            try await self.gitTrackingRemovalService.inspect(at: url)
        }
    }

    func validateGitTrackingBackupDirectory(_ url: URL, for plan: GitTrackingRemovalPlan) async throws {
        try validateGitTrackingRemovalState()
        try await gitTrackingRemovalService.validateBackupDirectory(url, for: plan)
    }

    func prepareGitTrackingBackupDirectory(for plan: GitTrackingRemovalPlan) async throws -> URL {
        try validateGitTrackingRemovalState()
        let destination = try await gitTrackingRemovalService.prepareAppBackupDirectory(in: Self.appDocumentsDirectory)
        try await gitTrackingRemovalService.validateBackupDirectory(destination, for: plan)
        return destination
    }

    func removeGitTracking(
        _ plan: GitTrackingRemovalPlan,
        backupDirectory: URL
    ) async throws -> GitTrackingRemovalResult {
        try await performGitTrackingRemoval(plan, backupDirectory: backupDirectory)
    }

    func removeGitTrackingWithoutBackup(_ plan: GitTrackingRemovalPlan) async throws -> GitTrackingRemovalResult {
        try await performGitTrackingRemoval(plan, backupDirectory: nil)
    }

    private func performGitTrackingRemoval(
        _ plan: GitTrackingRemovalPlan,
        backupDirectory: URL?
    ) async throws -> GitTrackingRemovalResult {
        try validateGitTrackingRemovalState()
        let protectedURLs = [plan.rootURL] + (backupDirectory.map { [$0] } ?? [])
        let protectedPaths = Set(protectedURLs.map(Self.canonicalFilePath(for:)))
        guard !protectedURLs.contains(where: Self.isGitTrackingRemovalInProgress(at:)) else {
            throw FolderPublicationError.busy
        }
        // The destination must be protected as long as the source. A clone or
        // local deletion there could erase both the verified copy and original.
        // Check the existing registry first so source/destination overlap within
        // this request still receives the service's specific backup error.
        Self.gitTrackingRemovalRoots.formUnion(protectedPaths)
        isRemovingGitTracking = true
        defer {
            Self.gitTrackingRemovalRoots.subtract(protectedPaths)
            isRemovingGitTracking = false
        }
        return try await folderPublication.withGitTrackingRemovalAvailability(at: plan.rootURL) {
            try await RepositoryOperationCoordinator.shared.withRepository(at: plan.rootURL) {
                try await self.removeGitTrackingWithLease(plan, backupDirectory: backupDirectory)
            }
        }
    }

    private func validateGitTrackingRemovalState() throws {
        guard !isDemoMode else {
            throw GitTrackingRemovalError.operation(String(localized: "Leave demo mode before changing a local folder."))
        }
        guard !isSyncing, !isBackgroundSyncing, !isRemovingGitTracking else {
            throw GitTrackingRemovalError.operation(String(localized: "Wait for the current Git operation to finish before removing tracking."))
        }
    }

    private func removeGitTrackingWithLease(
        _ plan: GitTrackingRemovalPlan,
        backupDirectory: URL?
    ) async throws -> GitTrackingRemovalResult {
        try Task.checkCancellation()
        let rootKey = Self.canonicalFilePath(for: plan.rootURL)
        let latest = try repoPersistenceStore.loadStrict(from: persistedReposURL)
        let removed = latest.filter { persistedWorkingCopyURL($0).map(Self.canonicalFilePath(for:)) == rootKey }
        let otherWorkingCopies = latest.compactMap { config -> String? in
            guard let url = persistedWorkingCopyURL(config) else { return nil }
            let path = Self.canonicalFilePath(for: url)
            return path == rootKey ? nil : path
        }
        guard !otherWorkingCopies.contains(where: { rootKey.hasPrefix($0 + "/") }) else {
            throw GitTrackingRemovalError.sourceInsideRepository
        }
        if let backupDirectory {
            let backupKey = Self.canonicalFilePath(for: backupDirectory)
            guard backupKey != rootKey, !backupKey.hasPrefix(rootKey + "/") else {
                throw GitTrackingRemovalError.backupInsideRepository
            }
            guard !otherWorkingCopies.contains(where: { path in
                path == backupKey || path.hasPrefix(backupKey + "/") || backupKey.hasPrefix(path + "/")
            }) else { throw GitTrackingRemovalError.backupInRepository }
        }
        // Persist before touching metadata. A write failure leaves .git in place.
        let remaining = try repoPersistenceStore.apply(removed.map { .remove(original: $0) }, to: persistedReposURL)
        repos = remaining
        persistedRepoSnapshot = Dictionary(uniqueKeysWithValues: remaining.map { ($0.id, $0) })
        for repo in removed { assistRepositoryRemovalHandler?(repo) }
        do {
            let result: GitTrackingRemovalResult
            if let backupDirectory {
                result = try await gitTrackingRemovalService.removeTrackingWithLease(plan, backupDirectory: backupDirectory)
            } else {
                result = try await gitTrackingRemovalService.removeTrackingWithoutBackupWithLease(plan)
            }
            finishGitTrackingRemoval(removed, rootKey: rootKey)
            return result
        } catch {
            if let removalError = error as? GitTrackingRemovalError,
               removalError.leavesRootDetached {
                // Reconnecting a new or missing .git here would expose the
                // wrong repository to sync, including after partial deletion.
                finishGitTrackingRemoval(removed, rootKey: rootKey)
                throw error
            }
            // Failures that leave the original in place restore its connection.
            // Restore only the removed records, preserving concurrent additions.
            do {
                let current = try repoPersistenceStore.loadStrict(from: persistedReposURL)
                let currentIDs = Set(current.map(\.id))
                let restored = try repoPersistenceStore.apply(
                    removed.filter { !currentIDs.contains($0.id) }.map { .add($0) },
                    to: persistedReposURL
                )
                repos = restored
                persistedRepoSnapshot = Dictionary(uniqueKeysWithValues: restored.map { ($0.id, $0) })
                assistInventoryChangeHandler?()
            } catch let restorationError {
                throw GitTrackingRemovalError.operation(String(localized: "Git metadata was preserved, but the repository connection could not be restored: \(restorationError.localizedDescription)"))
            }
            throw error
        }
    }

    private func finishGitTrackingRemoval(_ removed: [RepoConfig], rootKey: String) {
        Self.detachedGitTrackingRoots.insert(rootKey)
        for repo in removed {
            repoMutationGeneration[repo.id, default: 0] += 1
            if accessingSecurityScope.remove(repo.id) != nil, let url = resolvedCustomURLs[repo.id] {
                url.stopAccessingSecurityScopedResource()
            }
            resolvedCustomURLs.removeValue(forKey: repo.id)
            clearRemoteCredentials(for: repo.id)
            GitPushServerApprovalStore.shared.revoke(repoID: repo.id)
            clearCachedRepoState(for: repo.id)
        }
        assistInventoryChangeHandler?()
    }

    /// Resolve the fresh persisted configuration, rather than a stale UI copy.
    /// Descendant repositories retain their own bookmarks and configuration.
    private func persistedWorkingCopyURL(_ repo: RepoConfig) -> URL? {
        if let bookmark = repo.customVaultBookmarkData {
            var stale = false
            let grant: URL?
            if self.repo(id: repo.id)?.customVaultBookmarkData == bookmark, let cached = resolvedCustomURLs[repo.id] {
                grant = cached
            } else {
                grant = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            }
            guard let grant else { return nil }
            if let relative = repo.customVaultRelativePath, !relative.isEmpty {
                return grant.appendingPathComponent(relative, isDirectory: true)
            }
            return repo.customLocationIsParent
                ? grant.appendingPathComponent(repo.vaultFolderName, isDirectory: true)
                : grant
        }
        if let relative = repo.customVaultRelativePath {
            return Self.appDocumentsDirectory.appendingPathComponent(relative, isDirectory: true)
        }
        return repo.defaultVaultURL
    }

    func removeRepo(
        id: UUID,
        deleteLocalFiles: Bool = false,
        operationCoordinator: RepositoryOperationCoordinator = .shared
    ) async {
        guard let repo = repo(id: id) else { return }
        let vaultDir = vaultURL(for: id)
        if deleteLocalFiles && repo.isGitSyncManagedStorage {
            guard let vaultDir else {
                showError(message: VaultAccessError.unavailableFolder.localizedDescription)
                return
            }
            if Self.isGitTrackingRemovalInProgress(at: vaultDir) {
                showError(message: String(localized: "A Git history backup is in progress in this folder. Wait for it to finish before deleting local files."))
                return
            }
        }
        assistRepositoryRemovalHandler?(repo)

        // Existing local repositories are user-owned folders that may also be
        // managed by another app. Removing GitSync.md's bookmark must never
        // delete those files.
        if deleteLocalFiles && repo.isGitSyncManagedStorage, let vaultDir {
            // Cancellation above is synchronous, but detached libgit2 work may
            // still be unwinding. Delete only after the repository lease is ours.
            let deletionBlocked = (try? await operationCoordinator.withRepository(at: vaultDir) {
                try await MainActor.run {
                    // Removal may have begun while this deletion waited for its
                    // lease. Recheck before either files or settings disappear.
                    guard !Self.isGitTrackingRemovalInProgress(at: vaultDir) else { return true }
                    try FileManager.default.removeItem(at: vaultDir)
                    return false
                }
            }) ?? false
            if deletionBlocked {
                showError(message: String(localized: "A Git history backup is in progress in this folder. Wait for it to finish before deleting local files."))
                return
            }
        }

        clearCustomLocation(for: id)
        clearRemoteCredentials(for: id)
        GitPushServerApprovalStore.shared.revoke(repoID: id)
        clearCachedRepoState(for: id)
        repos.removeAll { $0.id == id }
        saveRepos()
        assistInventoryChangeHandler?()
    }

    private func clearCachedRepoState(for repoID: UUID) {
        changeCounts.removeValue(forKey: repoID)
        statusEntriesByRepo.removeValue(forKey: repoID)
        syncStateByRepo.removeValue(forKey: repoID)
        pullOutcomeByRepo.removeValue(forKey: repoID)
        diffByRepo.removeValue(forKey: repoID)
        branchesByRepo.removeValue(forKey: repoID)
        conflictSessionByRepo.removeValue(forKey: repoID)
        clearCommitHistoryCache(for: repoID)
        stashesByRepo.removeValue(forKey: repoID)
        tagsByRepo.removeValue(forKey: repoID)
    }

    func updateRepo(id: UUID, mutate: (inout RepoConfig) -> Void) {
        guard let idx = repoIndex(id: id) else { return }
        let oldRegistration = (repos[idx].assist.enabled, repos[idx].assist.channel)
        let oldInventory = (repos[idx].repoURL, repos[idx].branch, repos[idx].gitState.commitSHA, repos[idx].assist.excludedFromAutomaticSync)
        mutate(&repos[idx])
        let newRegistration = (repos[idx].assist.enabled, repos[idx].assist.channel)
        let newInventory = (repos[idx].repoURL, repos[idx].branch, repos[idx].gitState.commitSHA, repos[idx].assist.excludedFromAutomaticSync)
        saveRepos()
        if oldRegistration != newRegistration { assistConfigurationChangeHandler?() }
        if oldInventory != newInventory { assistInventoryChangeHandler?() }
    }

    @discardableResult
    func saveRepoConfiguration(
        id: UUID,
        repoURL: String,
        branch: String,
        authorName: String,
        authorEmail: String,
        authMethod: GitAuthMethod,
        credentials: GitRemoteCredentials
    ) async -> Bool {
        guard let idx = repoIndex(id: id) else {
            showError(message: String(localized: "Repository not found"))
            return false
        }

        let normalizedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let configuredBranch = normalizedBranch.isEmpty ? "main" : normalizedBranch
        if let issue = GitBranchName.validationMessage(configuredBranch) {
            showError(message: issue)
            return false
        }
        let trimmedRepoURL = repoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldRepo = repos[idx]

        if oldRepo.isCloned,
           !trimmedRepoURL.isEmpty,
           trimmedRepoURL != oldRepo.repoURL.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard let vaultDir = vaultURLForOperation(for: id) else { return false }
            let gitService = gitRepositoryFactory(vaultDir)
            if gitService.hasGitDirectory {
                let cloneURL = GitRemoteURL.cloneURLString(from: trimmedRepoURL) ?? trimmedRepoURL
                do {
                    try await gitService.setRemoteURL(name: "origin", url: cloneURL)
                } catch {
                    showError(message: String(localized: "Failed to update origin remote: \(error.localizedDescription)"))
                    return false
                }
            }
        }

        // The remote update suspends; the repository may have been removed or
        // the array reordered while it was in flight.
        guard let currentIndex = repoIndex(id: id) else {
            showError(message: String(localized: "Repository not found"))
            return false
        }
        if repos[currentIndex].repoURL != trimmedRepoURL {
            // The approval was given next to the previous address.
            GitPushServerApprovalStore.shared.revoke(repoID: id)
        }
        repos[currentIndex].repoURL = trimmedRepoURL
        repos[currentIndex].branch = configuredBranch
        repos[currentIndex].authorName = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        repos[currentIndex].authorEmail = authorEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        repos[currentIndex].authMethod = authMethod
        repos[currentIndex].authUsername = credentials.username.trimmingCharacters(in: .whitespacesAndNewlines)
        repos[currentIndex].gitHubAccountLogin = authMethod == .gitHubPAT ? activeGitHubAccountLogin : nil

        switch authMethod {
        case .httpsToken, .sshKey:
            saveRemoteCredentials(credentials, for: id)
        case .gitHubPAT, .none:
            clearRemoteCredentials(for: id)
        }

        repoMutationGeneration[id, default: 0] += 1
        saveRepos()
        detectChanges(repoID: id)
        assistInventoryChangeHandler?()
        return true
    }

    // MARK: - OAuth

    /// Runs GitHub OAuth. Errors show the usual alert unless `showsErrorAlert`
    /// is false (onboarding shows them inline instead). A cancelled sheet is
    /// not an error.
    @discardableResult
    func signInWithGitHub(showsErrorAlert: Bool = true) async -> GitHubSignInResult {
        do {
            let token = try await OAuthService.shared.signIn()
            try await activateGitHubAccount(token: token)
            return .signedIn
        } catch let oauthError as OAuthError where oauthError.isCancelled {
            return .cancelled
        } catch {
            if showsErrorAlert { showError(error) }
            return .failed(message: error.localizedDescription)
        }
    }

    /// Signs in with a personal access token. Errors show the usual alert
    /// unless `showsErrorAlert` is false (the token sheet shows them inline).
    @discardableResult
    func signInWithPAT(token: String, showsErrorAlert: Bool = true) async -> GitHubSignInResult {
        do {
            try await activateGitHubAccount(token: token)
            return .signedIn
        } catch {
            let message = String(localized: "Invalid token: \(error.localizedDescription)")
            if showsErrorAlert { showError(message: message) }
            return .failed(message: message)
        }
    }

    func switchGitHubAccount(login: String) async {
        guard let account = gitHubAccounts.first(where: { $0.login.caseInsensitiveCompare(login) == .orderedSame }),
              gitHubToken(for: account.login)?.isEmpty == false
        else { return }

        activeGitHubAccountLogin = account.login
        isSignedIn = true
        applyGitHubAccount(account)
        gitHubRepos = []
        saveGlobalSettings()
        await refreshRepos()
    }

    private func activateGitHubAccount(token: String) async throws {
        syncProgress = String(localized: "Fetching profile...")
        let user = try await GitHubService.fetchUser(token: token)
        let email = await GitHubService.commitEmail(for: user, token: token)

        let account = GitHubAccount(
            login: user.login,
            displayName: user.name ?? user.login,
            avatarURL: user.avatar_url ?? "",
            email: email
        )

        if let existingIndex = gitHubAccounts.firstIndex(where: { $0.login.caseInsensitiveCompare(account.login) == .orderedSame }) {
            gitHubAccounts[existingIndex] = account
        } else {
            gitHubAccounts.append(account)
        }

        activeGitHubAccountLogin = account.login
        KeychainService.save(key: Self.gitHubTokenKey(for: account.login), value: token)
        KeychainService.delete(key: "github_pat")
        isSignedIn = true
        applyGitHubAccount(account)

        isLoadingRepos = true
        defer { isLoadingRepos = false }
        gitHubRepos = try await GitHubService.fetchRepos(token: token)

        migrateRepoAccountOwnershipIfNeeded()
        saveGlobalSettings()
    }

    func refreshRepos() async {
        let token = pat
        guard !token.isEmpty else { return }
        isLoadingRepos = true
        defer { isLoadingRepos = false }
        do {
            gitHubRepos = try await GitHubService.fetchRepos(token: token)
        } catch {
            showError(error)
        }
    }

    func hydrateGitHubProfileIfNeeded() async {
        let token = pat
        guard !token.isEmpty else { return }

        let needsProfile = gitHubUsername.isEmpty
            || gitHubDisplayName.isEmpty
            || defaultAuthorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || defaultAuthorEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        guard needsProfile else { return }

        do {
            let user = try await GitHubService.fetchUser(token: token)

            if gitHubUsername.isEmpty {
                gitHubUsername = user.login
            }
            if gitHubDisplayName.isEmpty {
                gitHubDisplayName = user.name ?? user.login
            }
            if gitHubAvatarURL.isEmpty {
                gitHubAvatarURL = user.avatar_url ?? ""
            }
            if defaultAuthorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                defaultAuthorName = user.name ?? user.login
            }
            if defaultAuthorEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                defaultAuthorEmail = await GitHubService.commitEmail(for: user, token: token)
            }

            saveGlobalSettings()
        } catch {
            // Best-effort hydration for older sessions; keep existing values if unavailable.
        }
    }

    func signOut() {
        if isDemoMode {
            deactivateDemoMode()
            return
        }

        let login = activeGitHubAccountLogin
        if login.isEmpty {
            KeychainService.delete(key: "github_pat")
            clearGitHubSession()
        } else {
            removeGitHubAccount(login: login)
        }
        saveGlobalSettings()
    }

    func removeGitHubAccount(login: String) {
        KeychainService.delete(key: Self.gitHubTokenKey(for: login))
        gitHubAccounts.removeAll { $0.login.caseInsensitiveCompare(login) == .orderedSame }

        activeGitHubAccountLogin = gitHubAccounts.first(where: { gitHubToken(for: $0.login)?.isEmpty == false })?.login ?? ""
        if let account = activeGitHubAccount {
            isSignedIn = true
            applyGitHubAccount(account)
            gitHubRepos = []
        } else {
            clearGitHubSession()
        }
    }

    private func clearGitHubSession() {
        isSignedIn = false
        activeGitHubAccountLogin = ""
        gitHubUsername = ""
        gitHubDisplayName = ""
        gitHubAvatarURL = ""
        defaultAuthorName = ""
        defaultAuthorEmail = ""
        gitHubRepos = []
        isLoadingRepos = false
        hasCompletedOnboarding = false
    }

    // MARK: - Pull Outcome State

    func setPullOutcome(repoID: UUID, kind: PullOutcomeKind, message: String) {
        pullOutcomeByRepo[repoID] = PullOutcomeState(kind: kind, message: message, date: Date())
        // Failures are already logged by showError; record the rest per vault.
        if kind != .failed {
            DebugLogger.shared.info("pull", message, repo: repo(id: repoID)?.displayName)
        }
    }

    // Decoration reads run in a separate file; keep their publication ownership
    // at the same invalidation boundary as history pages and commit details.
    func beginHistoryDecorationRead(repoID: UUID) -> UUID {
        let request = UUID()
        historyDecorationRequestByRepo[repoID] = request
        return request
    }

    func canPublishHistoryDecorations(repoID: UUID, request: UUID) -> Bool {
        historyDecorationRequestByRepo[repoID] == request
            && repo(id: repoID)?.isCloned == true && !isDemoMode
            && hasLocalRepositoryAccess(repoID: repoID)
    }

    func finishHistoryDecorationRead(repoID: UUID, request: UUID) {
        if historyDecorationRequestByRepo[repoID] == request {
            historyDecorationRequestByRepo.removeValue(forKey: repoID)
        }
    }

    func holdHistoryDecorationPublicationForTesting(repoID: UUID) async {
        if let commitCachePublicationHook { await commitCachePublicationHook(repoID, nil) }
    }

    func clearCommitHistoryCache(for repoID: UUID) {
        // Retain an epoch tombstone across removal so an old response cannot
        // become current again if the same repository ID is re-added.
        commitCacheEpochByRepo[repoID] = UUID()
        historyRequestByRepo.removeValue(forKey: repoID)
        detailRequestByRepo.removeValue(forKey: repoID)
        historyDecorationRequestByRepo.removeValue(forKey: repoID)
        commitRefLabelsByRepo.removeValue(forKey: repoID)
        commitExtrasByRepo.removeValue(forKey: repoID)
        commitHistoryByRepo.removeValue(forKey: repoID)
        commitHistoryHasMoreByRepo.removeValue(forKey: repoID)
        commitDetailByRepo.removeValue(forKey: repoID)
    }

    // MARK: - Error Handling

    /// Shows a failed operation's error. A cancellation is not a failure: it
    /// says "Cancelled" on the progress line instead of raising an alert with
    /// raw text such as "Swift.CancellationError" (issue #353).
    func showError(_ error: Error, category: String = "general") {
        if error.isCancellation {
            syncProgress = String(localized: "Cancelled")
            DebugLogger.shared.info(category, "Operation cancelled")
            return
        }
        showError(message: error.localizedDescription, category: category)
    }

    func showError(message: String, category: String = "general") {
        // Count every sync failure toward the vault's "errors · 7d", even the
        // ones that become dedicated states below.
        let failingRepo = syncingRepoID.flatMap { repo(id: $0) }
        if let failingRepo { RepoErrorJournal.record(repoID: failingRepo.id) }
        // Sign-in expiry, push rejection, offline and unreachable-host errors
        // during a sync become dedicated states/toasts instead of an alert.
        if interceptSyncError(message: message, category: category) {
            DebugLogger.shared.warning(category, message, repo: failingRepo?.displayName)
            return
        }
        lastError = message
        showError = true
        DebugLogger.shared.error(category, message, repo: failingRepo?.displayName)
    }

    // MARK: - Demo Mode

    func activateDemoMode() {
        isDemoMode = true
        isSignedIn = true
        gitHubUsername = "demo-user"
        gitHubDisplayName = "Demo User"
        gitHubAvatarURL = ""
        defaultAuthorName = "Demo User"
        defaultAuthorEmail = "demo@example.com"

        // Create a demo repo that appears already cloned with sample content
        let demoRepo = RepoConfig(
            repoURL: "https://github.com/demo-user/my-project.git",
            branch: "main",
            authorName: "Demo User",
            authorEmail: "demo@example.com",
            vaultFolderName: "my-project",
            gitState: GitState(
                commitSHA: "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2",
                treeSHA: "f6e5d4c3b2a1f6e5d4c3b2a1f6e5d4c3b2a1f6e5",
                branch: "main",
                blobSHAs: [:],
                lastSyncDate: Date()
            )
        )

        repos = [demoRepo]
        saveRepos()
        saveGlobalSettings()

        // Write sample markdown files to the vault directory
        createDemoFiles(for: demoRepo)

        // Two pending edits so the reviewer can see the Changes list and
        // the push UI (the demo vault has no real git history).
        statusEntriesByRepo[demoRepo.id] = [
            GitStatusEntry(path: "notes/ideas.md", indexStatus: nil, workTreeStatus: .modified),
            GitStatusEntry(path: "notes/meeting-2026-02-10.md", indexStatus: nil, workTreeStatus: .untracked),
        ]
        changeCounts[demoRepo.id] = 2
    }

    func deactivateDemoMode() {
        let demoRepos = repos
        isDemoMode = false
        clearGitHubSession()

        // Remove demo repo files
        for repo in demoRepos {
            if let vaultDir = vaultURL(for: repo.id) {
                try? FileManager.default.removeItem(at: vaultDir)
            }
            clearCachedRepoState(for: repo.id)
        }
        repos = []
        saveRepos(replaceAll: true)
        isSyncing = false
        syncingRepoID = nil
        syncProgress = ""
        callbackNavigateToRepoID = nil
        callbackResult = nil
        pendingLFSAutoTrackingConfirmation = nil
        saveGlobalSettings()
    }

    private func createDemoFiles(for repo: RepoConfig) {
        let vaultDir = repo.defaultVaultURL
        let fm = FileManager.default

        // Create vault directory
        try? fm.createDirectory(at: vaultDir, withIntermediateDirectories: true)

        // Create a fake .git directory so the app considers it cloned
        let gitDir = vaultDir.appendingPathComponent(".git", isDirectory: true)
        try? fm.createDirectory(at: gitDir, withIntermediateDirectories: true)
        // Write a minimal HEAD file
        let headFile = gitDir.appendingPathComponent("HEAD")
        try? "ref: refs/heads/main\n".write(to: headFile, atomically: true, encoding: .utf8)

        let sampleFiles: [(String, String)] = [
            ("README.md", """
            # Welcome to GitSync.md 👋

            This is a **demo repository** showing how GitSync.md works.

            ## Features
            - 📥 **Pull** — fetch the latest changes from GitHub
            - 📤 **Push** — commit and push your local edits
            - 🔄 **Sync** — keep any repo in sync between your iPhone and GitHub

            ## How It Works
            1. Sign in with GitHub
            2. Pick a repository (or enter any URL)
            3. Clone it to your iPhone
            4. Edit files in the **Files** app or any app that reads from it
            5. Push your changes back to GitHub

            > Files live in the **Files** app under `On My iPhone › GitSync.md`
            """),
            ("notes/meeting-2026-02-10.md", """
            # Team Standup — Feb 10, 2026

            - Shipped v1.0 to App Store 🚀
            - Next sprint: collaboration features
            - @alice to investigate conflict resolution

            ## Product Review (Feb 7)
            - Approved new sync indicator design
            - Decided on 3-way merge strategy
            - Launch marketing site by end of month

            ### Action Items
            - [ ] Update onboarding flow
            - [ ] Add pull-to-refresh animation
            - [x] Fix branch detection on clone
            """),
            ("notes/ideas.md", """
            # Ideas & Backlog

            ## 🟢 In Progress
            - iPad split-view support
            - Conflict resolution UI

            ## 🔵 Planned
            - Branch switching
            - Multiple repository support
            - Shared team repositories

            ## 💡 Someday
            - End-to-end encryption option
            - Widget for sync status
            - Shortcuts integration
            """),
            ("config/settings.json", """
            {
              "project": "my-project",
              "version": "1.0.0",
              "sync": {
                "branch": "main",
                "autoCommit": false
              }
            }
            """),
        ]

        for (path, content) in sampleFiles {
            let fileURL = vaultDir.appendingPathComponent(path)
            let dir = fileURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? content.write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Callback Result State

/// Displayed briefly in the UI after a callback operation completes,
/// before redirecting back to the calling app.
struct CallbackResultState: Equatable {
    let repoID: UUID
    let action: String
    let isSuccess: Bool
    let message: String
}
