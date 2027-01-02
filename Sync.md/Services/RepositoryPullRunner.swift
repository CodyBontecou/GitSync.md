import Foundation

enum RepositoryPullResult: Sendable, Equatable {
    case updated(branch: String, commitSHA: String)
    case updatedWithAttention(branch: String, commitSHA: String, attention: PullPostUpdateAttention)
    case upToDate(branch: String, commitSHA: String)
    case blockedByLocalChanges(branch: String)
    case diverged(branch: String, aheadBy: Int, behindBy: Int)
    case remoteBranchMissing(branch: String)
    case authenticationOrTrustRequired(message: String, trustError: GitLFSSSHHostKeyTrustError?)
    case wrongBranch(expected: String, actual: String)
    case unavailable(message: String)
    /// Interrupted before a working-copy update. This is neither success nor
    /// an authentication/corruption failure; the caller may explicitly retry.
    case cancelled
    case failed(message: String)

    static var cancellationMessage: String {
        String(localized: "Pull was interrupted. Try pulling again when you're ready.")
    }

    var completedWithoutAttention: Bool {
        switch self {
        case .updated, .upToDate: true
        default: false
        }
    }

    /// The local commit SHA after the pull, when the result carries one.
    var newCommitSHA: String? {
        switch self {
        case .updated(_, let commitSHA), .upToDate(_, let commitSHA), .updatedWithAttention(_, let commitSHA, _):
            return commitSHA
        default:
            return nil
        }
    }
}

/// Pure, presentation-independent pull-only policy. Foreground UI adaptation
/// belongs in `AppState`; App Intents and future background triggers consume the
/// typed result directly. This never stages, commits, rebases, merges, or pushes.
struct RepositoryPullRunner: Sendable {
    func run(
        repository: any GitRepositoryProtocol,
        credentials: String,
        expectedBranch: String? = nil
    ) async -> RepositoryPullResult {
        do {
            try Task.checkCancellation()
            // Fetch, classification, and optional fast-forward are returned as
            // one typed result from one serialized repository operation.
            let execution = try await repository.executePullOnly(pat: credentials, expectedBranch: expectedBranch)
            let plan = execution.plan
            switch plan.action {
            case .fastForward:
                guard let result = execution.pullResult else {
                    return .failed(message: String(localized: "Pull did not return a fast-forward result."))
                }
                if let attention = result.attention {
                    return .updatedWithAttention(
                        branch: plan.branch,
                        commitSHA: result.newCommitSHA,
                        attention: attention
                    )
                }
                return result.updated
                    ? .updated(branch: plan.branch, commitSHA: result.newCommitSHA)
                    : .upToDate(branch: plan.branch, commitSHA: result.newCommitSHA)
            case .upToDate, .blockedByLocalChanges:
                // Equal OIDs (or "local changes") can hide files that an earlier
                // update never checked out. Never report that as up to date or
                // as user edits (issue #130).
                if let pending = plan.pendingCheckout, pending.needsFinishing {
                    return .updatedWithAttention(
                        branch: plan.branch,
                        commitSHA: plan.localCommitSHA,
                        attention: .workingTreeNotUpdated(pending)
                    )
                }
                // An up-to-date pull may have finished LFS hydration that an
                // earlier, interrupted run left behind (issue #353).
                if plan.action == .upToDate, let resumed = execution.pullResult {
                    if let attention = resumed.attention {
                        return .updatedWithAttention(branch: plan.branch, commitSHA: plan.localCommitSHA, attention: attention)
                    }
                    if resumed.updated {
                        return .updated(branch: plan.branch, commitSHA: plan.localCommitSHA)
                    }
                }
                return plan.action == .upToDate
                    ? .upToDate(branch: plan.branch, commitSHA: plan.localCommitSHA)
                    : .blockedByLocalChanges(branch: plan.branch)
            case .diverged:
                return .diverged(branch: plan.branch, aheadBy: plan.aheadBy, behindBy: plan.behindBy)
            case .remoteBranchMissing:
                return .remoteBranchMissing(branch: plan.branch)
            }
        } catch where error.isCancellation {
            return .cancelled
        } catch LocalGitError.sshHostKeyTrustRequired(let error) {
            return .authenticationOrTrustRequired(message: error.localizedDescription, trustError: error)
        } catch let error as LocalGitError {
            switch error {
            case .authenticationFailed:
                return .authenticationOrTrustRequired(message: error.localizedDescription, trustError: nil)
            case .pullBlockedByLocalChanges, .lfsHydrationBlockedByLocalChanges, .pullNotFinished:
                return .blockedByLocalChanges(branch: expectedBranch ?? "HEAD")
            case .pullDiverged:
                // A second ancestry check immediately before checkout protects
                // against another process changing same-named refs after the
                // initial plan. Exact counts are unavailable at this boundary,
                // but the typed diverged outcome still prevents mutation.
                return .diverged(branch: expectedBranch ?? "HEAD", aheadBy: 0, behindBy: 0)
            case .pullRemoteBranchMissing(let branch):
                return .remoteBranchMissing(branch: branch)
            case .wrongBranch(let expected, let actual):
                return .wrongBranch(expected: expected, actual: actual)
            case .notCloned, .repositoryCorrupted, .remoteServerNotApproved, .gitHubTokenNotAllowed:
                return .unavailable(message: error.localizedDescription)
            default:
                return .failed(message: error.localizedDescription)
            }
        } catch {
            return .failed(message: error.localizedDescription)
        }
    }
}
