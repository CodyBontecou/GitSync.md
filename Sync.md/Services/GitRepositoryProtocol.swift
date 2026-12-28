import Foundation

struct PullExecutionResult: Sendable {
    let plan: PullPlan
    let pullResult: LocalPullResult?
}

/// A lease captured by automatic push safety validation and enforced again against the
/// push server's live advertisement. Manual foreground pushes may omit it.
struct PushSafetyExpectation: Sendable, Equatable {
    let branch: String
    /// Validated HEAD before publication; the parent when creating a commit.
    let localCommitSHA: String
    let remoteCommitSHA: String
    let remoteIdentity: GitRemoteIdentity

    init(branch: String, localCommitSHA: String, remoteCommitSHA: String, remoteIdentity: GitRemoteIdentity) {
        self.branch = branch
        self.localCommitSHA = localCommitSHA
        self.remoteCommitSHA = remoteCommitSHA
        self.remoteIdentity = remoteIdentity
    }

    /// Convenience for remotes without a distinct pushurl.
    init(branch: String, localCommitSHA: String, remoteCommitSHA: String, remoteURL: String) {
        self.init(
            branch: branch,
            localCommitSHA: localCommitSHA,
            remoteCommitSHA: remoteCommitSHA,
            remoteIdentity: GitRemoteIdentity(fetchURL: remoteURL, pushURL: remoteURL)
        )
    }
}

protocol GitRepositoryProtocol: Sendable {
    var hasGitDirectory: Bool { get }

    func clone(remoteURL: String, pat: String, branch: String?) async throws -> LocalCloneResult
    /// Re-runs Git LFS hydration for the whole worktree (retry after an SSH
    /// host-key trust prompt unblocked hydration).
    func hydrateLFSObjects(pat: String) async throws -> GitLFSHydrateResult
    func setRemoteURL(name: String, url: String) async throws
    func pullPlan(pat: String) async throws -> PullPlan
    func pull(pat: String) async throws -> LocalPullResult
    /// Fetch, classify, and conditionally fast-forward under one repository operation.
    func executePullOnly(pat: String, expectedBranch: String?) async throws -> PullExecutionResult
    /// Apply a fast-forward after `pullPlan` has already fetched origin.
    func pullFastForward(branch: String, pat: String) async throws -> LocalPullResult
    func finishPendingCheckout() async throws -> PendingCheckoutCompletion
    /// Rebase local commits onto origin/<branch> after `pullPlan` has already fetched origin.
    func pullRebase(branch: String, pat: String, authorName: String, authorEmail: String) async throws -> LocalPullResult
    func unifiedDiff(path: String?) async throws -> UnifiedDiffResult
    func listBranches() async throws -> BranchInventory
    func createBranch(name: String) async throws
    func switchBranch(name: String) async throws
    /// Check out a remote-tracking branch (`origin/feature-x`) as a local
    /// branch that tracks it, reusing an existing local branch of that name.
    /// Returns the local branch name.
    @discardableResult
    func checkoutRemoteBranch(remoteName: String) async throws -> String
    func deleteBranch(name: String) async throws
    func mergeBranch(name: String, authorName: String, authorEmail: String) async throws -> MergeResult
    func pushCurrentBranch(
        pat: String,
        expectedBranch: String?,
        safetyExpectation: PushSafetyExpectation?
    ) async throws
    func revertCommit(oid: String, message: String, authorName: String, authorEmail: String) async throws -> RevertResult
    func completeMerge(message: String, authorName: String, authorEmail: String) async throws -> MergeFinalizeResult
    func abortMerge() async throws
    func continueRebase(pat: String, authorName: String, authorEmail: String) async throws -> LocalPullResult
    func abortRebase() async throws
    func conflictSession() async throws -> ConflictSession
    func conflictDetail(path: String) async throws -> ConflictFileDetail
    func resolveConflict(path: String, strategy: ConflictResolutionStrategy) async throws
    func resolveConflictWithContent(
        path: String,
        content: Data,
        additionalPathsToRemove: [String]
    ) async throws
    func commitLocal(message: String, authorName: String, authorEmail: String) async throws -> String
    func lfsAutoTrackingCandidates(paths: [String]?) async throws -> [GitLFSAutoTrackingCandidate]
    func stage(path: String, oldPath: String?) async throws
    func stage(path: String, oldPath: String?, lfsAutoTrack: Bool) async throws
    func stageAll() async throws
    func stageAll(lfsAutoTrack: Bool) async throws
    func unstage(path: String, oldPath: String?) async throws
    func discardChanges(path: String) async throws
    func discardAllChanges() async throws
    func resetPreview(to targetSHA: String) async throws -> LocalGitService.ResetPreview
    func resetCurrentBranch(to targetSHA: String, mode: GitResetMode) async throws
    func resetToRemote() async throws
    func trackedPaths(matching target: GitUntrackTarget) async throws -> [String]
    func stopTracking(_ target: GitUntrackTarget, authorName: String, authorEmail: String) async throws -> GitUntrackResult
    func commitAndPush(
        message: String,
        authorName: String,
        authorEmail: String,
        pat: String,
        expectedBranch: String?,
        safetyExpectation: PushSafetyExpectation?
    ) async throws -> LocalPushResult
    func listStashes() async throws -> [GitStashEntry]
    func saveStash(message: String, authorName: String, authorEmail: String, includeUntracked: Bool) async throws -> GitStashEntry
    func applyStash(index: Int, reinstateIndex: Bool) async throws -> StashApplyResult
    func popStash(index: Int, reinstateIndex: Bool) async throws -> StashApplyResult
    func dropStash(index: Int) async throws
    func listTags() async throws -> [GitTag]
    func createTag(name: String, targetOID: String?, message: String?, authorName: String, authorEmail: String) async throws -> GitTag
    func deleteTag(name: String) async throws
    func pushTag(name: String, pat: String) async throws
    func fetchRemote(pat: String) async throws
    func commitHistory(limit: Int, skip: Int) async throws -> [GitCommitSummary]
    func commitDetail(oid: String) async throws -> GitCommitDetail
    func repoInfo() async throws -> LocalRepoInfo
}

extension GitRepositoryProtocol {
    func resetPreview(to targetSHA: String) async throws -> LocalGitService.ResetPreview {
        throw LocalGitError.notCloned
    }

    func resetCurrentBranch(to targetSHA: String, mode: GitResetMode) async throws {
        throw LocalGitError.notCloned
    }

    func resetToRemote() async throws {
        throw LocalGitError.notCloned
    }

    /// Test doubles that never leave a checkout behind HEAD have nothing to finish.
    func finishPendingCheckout() async throws -> PendingCheckoutCompletion {
        PendingCheckoutCompletion(restoredPaths: [], keptLocalPaths: [], remainingStalePaths: [])
    }

    func trackedPaths(matching target: GitUntrackTarget) async throws -> [String] {
        throw LocalGitError.notCloned
    }

    func stopTracking(_ target: GitUntrackTarget, authorName: String, authorEmail: String) async throws -> GitUntrackResult {
        throw LocalGitError.notCloned
    }

    func clone(remoteURL: String, pat: String) async throws -> LocalCloneResult {
        try await clone(remoteURL: remoteURL, pat: pat, branch: nil)
    }

    func pushCurrentBranch(pat: String) async throws {
        try await pushCurrentBranch(pat: pat, expectedBranch: nil, safetyExpectation: nil)
    }

    func pushCurrentBranch(pat: String, expectedBranch: String?) async throws {
        try await pushCurrentBranch(
            pat: pat,
            expectedBranch: expectedBranch,
            safetyExpectation: nil
        )
    }

    func commitAndPush(
        message: String,
        authorName: String,
        authorEmail: String,
        pat: String
    ) async throws -> LocalPushResult {
        try await commitAndPush(
            message: message,
            authorName: authorName,
            authorEmail: authorEmail,
            pat: pat,
            expectedBranch: nil,
            safetyExpectation: nil
        )
    }

    func commitAndPush(
        message: String,
        authorName: String,
        authorEmail: String,
        pat: String,
        expectedBranch: String?
    ) async throws -> LocalPushResult {
        try await commitAndPush(
            message: message,
            authorName: authorName,
            authorEmail: authorEmail,
            pat: pat,
            expectedBranch: expectedBranch,
            safetyExpectation: nil
        )
    }
}
